# syntax=docker/dockerfile:1.6

# ---- Builder: compile native gems with full toolchain ----
FROM ruby:4.0.10-slim AS builder

RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential \
    pkg-config \
    libsqlite3-dev \
    libyaml-dev \
    libxml2-dev \
    libxslt-dev \
    libopenblas-dev \
    liblapacke-dev \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app

COPY Gemfile Gemfile.lock ./
RUN gem install bundler -v 4.1.4 --no-document && bundle config set --local without development \
 && bundle config set --local build.numo-linalg-alt "--with-blas=openblas --with-lapacke=lapacke" \
 && bundle install --jobs 4 \
 && rm -rf /usr/local/bundle/cache \
           /usr/local/bundle/ruby/*/cache \
 && find /usr/local/bundle -name '*.so' -exec strip --strip-unneeded {} +

# ---- Runtime: slim image with only what's needed at run time ----
FROM ruby:4.0.10-slim

RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    python3-numpy ffmpeg \
    sox \
    libsox-fmt-mp3 \
    opus-tools \
    tzdata \
    libopenblas0-pthread \
    liblapacke \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app

COPY --from=builder /usr/local/bundle /usr/local/bundle

COPY . .

RUN mkdir -p db log pids web

COPY docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
RUN chmod +x /usr/local/bin/docker-entrypoint.sh

ENTRYPOINT ["docker-entrypoint.sh"]
CMD ["bundle", "exec", "ruby", "--yjit", "lib/bot.rb"]
