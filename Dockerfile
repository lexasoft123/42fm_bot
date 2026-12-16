# syntax=docker/dockerfile:1.6

# ---- Builder: compile native gems with full toolchain ----
FROM ruby:4.0-slim AS builder

RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential \
    pkg-config \
    libsqlite3-dev \
    libxml2-dev \
    libxslt-dev \
    libopenblas-dev \
    liblapacke-dev \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app

COPY Gemfile Gemfile.lock ./
RUN bundle config set --local without development \
 && bundle config set --local build.numo-linalg-alt "--with-blas=openblas --with-lapacke=lapacke" \
 && bundle install --jobs 4 \
 && rm -rf /usr/local/bundle/cache \
           /usr/local/bundle/ruby/*/cache \
 && find /usr/local/bundle -name '*.so' -exec strip --strip-unneeded {} + 2>/dev/null || true

FROM ruby:4.0-slim AS audio
RUN apt-get update && apt-get install -y --no-install-recommends python3-venv ca-certificates \
 && python3 -m venv /opt/audio
ENV PATH="/opt/audio/bin:${PATH}" HF_HOME=/opt/audio/hf
RUN pip install --no-cache-dir --index-url https://download.pytorch.org/whl/cpu torch==2.8.0+cpu \
 && pip install --no-cache-dir numpy==2.3.5 demucs==4.1.0
RUN HF_HUB_DISABLE_XET=1 python - <<'PY'
from hashlib import sha256
from pathlib import Path
from huggingface_hub import hf_hub_download
for name, digest in [('htdemucs.yaml', '239c445d0b14454d541ad8bd9bb271c9e536d267e8a4625208744cbb2e7bb66c'),
                     ('955717e8.safetensors', 'd9fa14133cfcc034a6758923bb3a8ca9f8dfd0b582134643bbf83f72c17576dd')]:
    path = hf_hub_download('adefossez/HTDemucs', name)
    assert sha256(Path(path).read_bytes()).hexdigest() == digest
PY
RUN HF_HUB_OFFLINE=1 python -c "from demucs.hf import get_hf_model; get_hf_model('htdemucs')"

# ---- Runtime: slim image with only what's needed at run time ----
FROM ruby:4.0-slim

RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    python3 ffmpeg rubberband-cli \
    sox \
    libsox-fmt-mp3 \
    opus-tools \
    tzdata \
    libopenblas0-pthread \
    liblapacke \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app

COPY --from=audio /opt/audio /opt/audio
ENV PATH="/opt/audio/bin:${PATH}" HF_HOME=/opt/audio/hf HF_HUB_OFFLINE=1

COPY --from=builder /usr/local/bundle /usr/local/bundle

COPY . .

RUN mkdir -p db log pids web

COPY docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
RUN chmod +x /usr/local/bin/docker-entrypoint.sh

ENTRYPOINT ["docker-entrypoint.sh"]
CMD ["bundle", "exec", "ruby", "lib/bot.rb"]
