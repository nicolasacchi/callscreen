# syntax=docker/dockerfile:1
# check=error=true

# This Dockerfile is designed for production. Use with Kamal or build by hand:
#   docker build -t callscreen .
#   docker run -d -p 80:80 -e RAILS_MASTER_KEY=... --name callscreen callscreen

# Make sure RUBY_VERSION matches the Ruby version in .ruby-version
ARG RUBY_VERSION=3.4.13
FROM docker.io/library/ruby:$RUBY_VERSION-slim AS base

WORKDIR /rails

# Runtime dependencies. python3 + ffmpeg are needed for the in-container
# voice cloning pipeline (Chatterbox runs out of /opt/tts_venv, see the
# tts_build stage below).
RUN apt-get update -qq && \
    apt-get install --no-install-recommends -y \
      curl libjemalloc2 sqlite3 \
      ffmpeg \
      python3 python3-venv && \
    ln -s /usr/lib/$(uname -m)-linux-gnu/libjemalloc.so.2 /usr/local/lib/libjemalloc.so && \
    rm -rf /var/lib/apt/lists /var/cache/apt/archives

ENV RAILS_ENV="production" \
    BUNDLE_DEPLOYMENT="1" \
    BUNDLE_PATH="/usr/local/bundle" \
    BUNDLE_WITHOUT="development:test" \
    LD_PRELOAD="/usr/local/lib/libjemalloc.so" \
    SOLID_QUEUE_IN_PUMA="1" \
    TZ="Europe/Rome" \
    TTS_VENV_PYTHON="/opt/tts_venv/bin/python" \
    HF_HOME="/rails/storage/.hf_cache"

# === Python TTS build stage =============================================
# Compiles + installs Chatterbox (CPU torch) into a venv that the final
# image then copies whole. Separate stage keeps build tooling (gcc, pip
# headers) out of the final image, but we still pay the disk cost for
# torch + chatterbox model code (~1.5 GB).
FROM base AS tts_build

RUN apt-get update -qq && \
    apt-get install --no-install-recommends -y \
      python3-pip python3-dev build-essential gcc git ca-certificates curl && \
    rm -rf /var/lib/apt/lists /var/cache/apt/archives

# Kokoro pins to Python <3.13 but the base image ships Python 3.13. Use uv
# to install a standalone Python 3.12 build into /opt/python and create the
# tts venv from it. uv itself is only needed at build time.
#
# torch and the TTS packages MUST install in a single pip invocation with
# --index-url pinned to the CPU wheel index. Split across two `pip install`
# calls (as this used to be), chatterbox-tts's own torch requirement is
# resolved in a separate solve against pip's default (PyPI) index — which
# silently reinstalls torch WITHOUT the +cpu tag, dragging in ~10 unused
# nvidia-cu12-* CUDA packages (multi-GB, useless on this CPU-only host) and
# turning a normally-cached build step into an 8+ minute reinstall. Verified
# in prod build 2026-07-10 (installed torch-2.13.0+cpu, then silently
# reinstalled plain torch-2.6.0 with full CUDA deps in the second call).
#
# All direct packages are pinned to the exact combo verified in that prod
# build so a future upstream release can't drift in silently (SUP-1).
# chatterbox-tts 0.1.7 itself requires torch==2.6.0 / torchaudio==2.6.0 /
# numpy<2 on Python 3.12, so these pins can never conflict with its own
# solve; torchaudio is listed explicitly so it isn't left as an unpinned
# transitive dep.
#
# Residual risk: no --require-hashes. Hash-pinning needs the full transitive
# closure (torch, librosa, transformers, gradio, …) resolved with hashes,
# which must be generated on a build host — the procedure is documented in
# docs/ops/security-and-backup-runbook.md ("Pin the Python TTS supply
# chain"). Both indexes involved serve sha256 fragments, so a committed
# requirements-tts.lock with hashes is feasible as a follow-up. Exact pins
# still make every build byte-identical at the direct-dependency level.
#
# setuptools is pinned because Chatterbox's watermarker (resemble-perth)
# imports pkg_resources, which newer releases no longer ship. perth hides that
# import error, so the image built fine and every Chatterbox render failed. The
# last command loads the engines, so a broken combination stops the build.
ENV UV_PYTHON_INSTALL_DIR=/opt/python
RUN curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR=/usr/local/bin sh && \
    uv python install 3.12 && \
    "$(uv python find 3.12)" -m venv /opt/tts_venv && \
    /opt/tts_venv/bin/python -m pip install --upgrade pip && \
    /opt/tts_venv/bin/python -m pip install --no-cache-dir \
        --index-url https://download.pytorch.org/whl/cpu \
        --extra-index-url https://pypi.org/simple \
        torch==2.6.0 torchaudio==2.6.0 \
        chatterbox-tts==0.1.7 kokoro==0.9.4 soundfile==0.14.0 numpy==1.26.4 \
        setuptools==80.9.0 && \
    /opt/tts_venv/bin/python -I -c "import chatterbox.mtl_tts, kokoro, perth; perth.PerthImplicitWatermarker()"

# === Ruby gem build stage ===============================================
FROM base AS ruby_build

RUN apt-get update -qq && \
    apt-get install --no-install-recommends -y build-essential git libyaml-dev pkg-config && \
    rm -rf /var/lib/apt/lists /var/cache/apt/archives

# Install application gems
COPY Gemfile Gemfile.lock ./

RUN bundle install && \
    rm -rf ~/.bundle/ "${BUNDLE_PATH}"/ruby/*/cache "${BUNDLE_PATH}"/ruby/*/bundler/gems/*/.git && \
    # -j 1 disable parallel compilation to avoid a QEMU bug: https://github.com/rails/bootsnap/issues/495
    bundle exec bootsnap precompile -j 1 --gemfile

# Copy application code
COPY . .

# Precompile bootsnap code for faster boot times.
RUN bundle exec bootsnap precompile -j 1 app/ lib/

# Precompiling assets for production without requiring secret RAILS_MASTER_KEY
RUN SECRET_KEY_BASE_DUMMY=1 ./bin/rails assets:precompile

# === Final image ========================================================
FROM base

# Run and own only the runtime files as a non-root user for security
RUN groupadd --system --gid 1000 rails && \
    useradd rails --uid 1000 --gid 1000 --create-home --shell /bin/bash

# Copy built artifacts: gems, application, and the Python TTS venv
COPY --chown=rails:rails --from=ruby_build "${BUNDLE_PATH}" "${BUNDLE_PATH}"
COPY --chown=rails:rails --from=ruby_build /rails /rails
COPY --chown=rails:rails --from=tts_build /opt/python /opt/python
COPY --chown=rails:rails --from=tts_build /opt/tts_venv /opt/tts_venv

RUN mkdir -p /rails/storage/recordings /rails/storage/greetings \
             /rails/storage/voice_samples /rails/storage/.hf_cache && \
    chown -R rails:rails /rails/storage

USER 1000:1000

# Entrypoint prepares the database.
ENTRYPOINT ["/rails/bin/docker-entrypoint"]

# Start server via Thruster by default, this can be overwritten at runtime
EXPOSE 80
HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
  CMD curl -fsS http://localhost/up || exit 1
CMD ["./bin/thrust", "./bin/rails", "server"]
