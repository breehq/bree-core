# The core as a release (ADR 0029). Build: docker build -t bree-core .
ARG BUILDER=hexpm/elixir:1.19.7-erlang-28.5.0.9-debian-trixie-20261123-slim
ARG RUNNER=debian:trixie-20261123-slim

FROM ${BUILDER} AS build
RUN apt-get update && apt-get install -y --no-install-recommends build-essential git ca-certificates \
  && rm -rf /var/lib/apt/lists/*
WORKDIR /src
ENV MIX_ENV=prod
RUN mix local.hex --force && mix local.rebar --force
COPY mix.exs mix.lock ./
RUN mix deps.get --only prod && mkdir config
COPY config/config.exs config/prod.exs config/
RUN mix deps.compile
COPY priv priv
COPY lib lib
COPY rel rel
COPY config/runtime.exs config/
RUN mix compile --warnings-as-errors && mix release

FROM ${RUNNER}
RUN apt-get update && apt-get install -y --no-install-recommends libstdc++6 openssl libncurses6 locales ca-certificates \
  && rm -rf /var/lib/apt/lists/* \
  && sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen && locale-gen
ENV LANG=en_US.UTF-8 LANGUAGE=en_US:en LC_ALL=en_US.UTF-8 MIX_ENV=prod PHX_SERVER=true
WORKDIR /app
RUN useradd --system --uid 65532 --home /app bree && chown bree /app
COPY --from=build --chown=bree:root /src/_build/prod/rel/bree ./
USER 65532
EXPOSE 4100 4101 9100
CMD ["/app/bin/bree", "start"]
