FROM rocker/binder:latest

# Set environment variables
ENV NB_USER=jovyan
ENV NB_UID=1000
ENV NB_GID=100
ENV CODE_SERVER_EXT=/opt/share/code-server
ARG JULIA_VERSION=1.10.10

# Switch to root for installing system dependencies
USER root

# Copy system dependency manifest
COPY apt.txt /tmp/apt.txt

# Install system dependencies from apt.txt
RUN apt-get update \
    && grep -Ev '^\s*($|#)' /tmp/apt.txt > /tmp/apt-packages.txt \
    && apt-get install -y --no-install-recommends $(cat /tmp/apt-packages.txt) \
    && fc-cache -fv \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/* /tmp/apt-packages.txt

# (Playwright block unchanged: keep your commented lines here)

# Install Julia from the official binaries so Binder builds always have Julia.
RUN set -eux; \
        arch="$(dpkg --print-architecture)"; \
        case "$arch" in \
            amd64) julia_arch="x86_64"; julia_path="x64" ;; \
            arm64) julia_arch="aarch64"; julia_path="aarch64" ;; \
            *) echo "Unsupported architecture: $arch"; exit 1 ;; \
        esac; \
        julia_major_minor="$(echo "$JULIA_VERSION" | awk -F. '{print $1"."$2}')"; \
        julia_tgz="julia-${JULIA_VERSION}-linux-${julia_arch}.tar.gz"; \
        julia_url="https://julialang-s3.julialang.org/bin/linux/${julia_path}/${julia_major_minor}/${julia_tgz}"; \
        curl -fsSL "$julia_url" -o /tmp/julia.tar.gz; \
        tar -xzf /tmp/julia.tar.gz -C /opt; \
        ln -s /opt/julia-${JULIA_VERSION}/bin/julia /usr/local/bin/julia; \
        rm -f /tmp/julia.tar.gz

# Octave add-on packages are installed through apt.txt to keep Binder builds deterministic.

# Julia packages live outside $HOME (a mounted home volume would hide them) and belong to the notebook user.
# Everything that installs Julia packages below runs as ${NB_USER}: files created as root made ~/.julia unwritable before.
ENV JULIA_DEPOT_PATH=/opt/julia_depot
RUN mkdir -p ${JULIA_DEPOT_PATH} && chown -R ${NB_USER}:users ${JULIA_DEPOT_PATH}

# Install Julia visualization packages (as the notebook user, so the IJulia kernel is registered for that user).
USER ${NB_USER}
RUN julia -e 'using Pkg; Pkg.add(["IJulia", "Plots", "GR", "VegaLite"]); for pkg in ["PlotlyJS", "Makie"]; try; Pkg.add(pkg); catch err; @warn "Skipping optional Julia package" package=pkg exception=err; end; end'
USER root

# Ensure Jupyter config is writable for NB_USER during extension setup.
RUN mkdir -p /home/${NB_USER}/.jupyter \
    && chown -R ${NB_USER}:users /home/${NB_USER}/.jupyter

# Switch back to jovyan user
USER ${NB_USER}

# Copy configuration files
COPY requirements.txt install.R /tmp/

RUN pip install --no-cache-dir --requirement /tmp/requirements.txt \
    && PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1 pip install --no-cache-dir vl-convert-python selenium playwright \
    && playwright install chromium \
    && if python -c "import nbgitpuller" >/dev/null 2>&1; then \
         jupyter server extension enable --py nbgitpuller --sys-prefix; \
       else \
         echo "nbgitpuller is not installed; skipping extension enable."; \
       fi

# Node side of the D3 adapter: npm playwright of the same version as the Python one, using the Chromium installed above.
USER root
RUN mkdir -p /opt/npm-tools && chown ${NB_USER}:users /opt/npm-tools
USER ${NB_USER}
RUN set -e; \
    PW="$(python -c 'import importlib.metadata as m; print(m.version("playwright"))')"; \
    cd /opt/npm-tools && npm init -y >/dev/null && \
    PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1 npm install --no-audit --no-fund "playwright@${PW}" && \
    node -e "const {chromium}=require('playwright');(async()=>{const b=await chromium.launch();console.log('node playwright ok',b.version());await b.close()})()"
ENV NODE_PATH=/opt/npm-tools/node_modules
       
# Kaleido (plotly write_image) needs a Chrome. Use Chrome for Testing on amd64
# and the Chromium installed by Playwright on arm64.
ENV BROWSER_PATH=/home/${NB_USER}/.local/bin/kaleido-chrome
RUN set -e; \
    mkdir -p "$(dirname "${BROWSER_PATH}")"; \
    if [ "$(dpkg --print-architecture)" = "amd64" ]; then \
        chrome="$(python -c 'import kaleido; print(kaleido.get_chrome_sync())')"; \
        test -x "${chrome}"; \
        ln -sf "${chrome}" "${BROWSER_PATH}"; \
    else \
        chrome="$(ls -d /home/${NB_USER}/.cache/ms-playwright/chromium-*/chrome-linux*/chrome \
                         /home/${NB_USER}/.cache/ms-playwright/chromium_headless_shell-*/chrome-linux*/headless_shell 2>/dev/null | head -n1)"; \
        test -x "${chrome}" || { echo "no Playwright Chromium found"; exit 1; }; \
        echo "Kaleido will use ${chrome}"; \
        ln -sf "${chrome}" "${BROWSER_PATH}"; \
    fi; \
    python -c "import plotly.graph_objects as go; go.Figure(go.Scatter(x=[1,2,3], y=[1,3,2])).write_image('/tmp/kaleido_check.png')"; \
    rm -f /tmp/kaleido_check.png

# Install R packages
RUN INSTALL_GITHUB_PACKAGES=1 Rscript /tmp/install.R

# Ensure bookdown/knitr stack is present even if optional packages in install.R fail.
RUN Rscript -e 'options(repos = c(CRAN = "https://cloud.r-project.org")); install.packages(c("knitr", "rmarkdown", "bookdown", "xfun"), dependencies = TRUE)'

# Bundle repository teaching material in the image workspace.
USER root
COPY work/ /home/${NB_USER}/work/
RUN chown -R ${NB_USER}:users /home/${NB_USER}/work

# Packages of the Julia drivers, installed from the code repo's driver projects (passed as build context "acmrep").
# At run time Julia is offline (driver.json), so whatever is missing here makes every Julia figure fail.
USER root
COPY --from=acmrep --chown=${NB_UID}:${NB_GID} impl/plots_jl/driver/ /opt/julia_projects/plots_jl/
COPY --from=acmrep --chown=${NB_UID}:${NB_GID} impl/makie/driver/    /opt/julia_projects/makie/
USER ${NB_USER}
RUN set -e; \
    for lib in plots_jl makie; do \
        d="/opt/julia_projects/${lib}"; \
        echo "== Julia driver: ${lib}"; \
        if [ ! -f "${d}/Manifest.toml" ]; then \
            echo "WARNING: ${lib} has no Manifest.toml; the newest versions are installed and not pinned"; \
        fi; \
        JULIA_PKG_OFFLINE=false julia --project="${d}" -e 'using Pkg; Pkg.instantiate(); Pkg.precompile()'; \
        case "${lib}" in \
            plots_jl) check='using JSON, Colors, Plots; plot(1:3); savefig("/tmp/dvr_julia_check.png")' ;; \
            makie)    check='using JSON, Colors, CairoMakie; save("/tmp/dvr_julia_check.png", lines(1:3))' ;; \
        esac; \
        JULIA_PKG_OFFLINE=true GKSwstype=100 julia --project="${d}" -e "${check}; println(\"${lib} driver ok\")"; \
        rm -f /tmp/dvr_julia_check.png; \
    done

# Clean up
USER root
RUN rm -f /tmp/requirements.txt /tmp/install.R /tmp/apt.txt
RUN chown -R ${NB_USER}:users /opt/share/code-server

USER ${NB_USER}

RUN code-server --extensions-dir ${CODE_SERVER_EXT} \
      --install-extension dnut.rewrap-revived@18.3.0 \
      --install-extension james-yu.latex-workshop@10.21.1 \
      --install-extension mjpvs.latex-previewer@0.9.9 \
      --install-extension torn4dom4n.latex-support@3.10.0 \
    && code-server --extensions-dir ${CODE_SERVER_EXT} --list-extensions --show-versions

# Set working directory
WORKDIR /home/${NB_USER}/work

# Expose Jupyter port
EXPOSE 8888
