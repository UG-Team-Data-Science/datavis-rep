FROM rocker/binder:latest

# Set environment variables
ENV NB_USER=jovyan
ENV NB_UID=1000
ENV NB_GID=100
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



# Install R packages
RUN INSTALL_GITHUB_PACKAGES=1 Rscript /tmp/install.R

# Ensure bookdown/knitr stack is present even if optional packages in install.R fail.
RUN Rscript -e 'options(repos = c(CRAN = "https://cloud.r-project.org")); install.packages(c("knitr", "rmarkdown", "bookdown", "xfun"), dependencies = TRUE)'

# Bundle repository teaching material in the image workspace.
USER root
COPY work/ /home/${NB_USER}/work/
RUN chown -R ${NB_USER}:users /home/${NB_USER}/work

# Packages of the Julia drivers (Plots.jl and Makie) of ACMREP-2027-paper-code, pinned by each committed Manifest.toml.
# At run time Julia is offline (JULIA_PKG_OFFLINE=true in impl/<lib>/driver.json), so whatever is missing here makes every Julia figure fail.
# REQUIRE_JULIA_DRIVERS=1 (default): the build stops when a driver folder is not inside work/ of the build context.
# Use --build-arg REQUIRE_JULIA_DRIVERS=0 for a build without the Julia drivers (they are then skipped, with a message).
ARG JULIA_IMPL_DIR=/home/${NB_USER}/work/ACMREP-2027-paper-code/impl
ARG REQUIRE_JULIA_DRIVERS=1
# Each driver is then loaded as a run loads it (offline, no display) and draws a picture, so a missing package or library fails the build here.
USER ${NB_USER}
RUN set -e; \
    for lib in plots_jl makie; do \
        d="${JULIA_IMPL_DIR}/${lib}/driver"; \
        if [ ! -f "${d}/Project.toml" ]; then \
            echo "Julia driver project not found: ${d}/Project.toml"; \
            if [ "${REQUIRE_JULIA_DRIVERS}" = "1" ]; then exit 1; fi; \
            continue; \
        fi; \
        echo "== Julia driver: ${lib}"; \
        if [ ! -f "${d}/Manifest.toml" ]; then \
            echo "WARNING: ${lib} has no committed Manifest.toml; the newest versions are installed and not pinned (copy ${d}/Manifest.toml out and commit it)"; \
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
USER ${NB_USER}

# Set working directory
WORKDIR /home/${NB_USER}/work

# Expose Jupyter port
EXPOSE 8888
