# The image eagent's CI jobs run in (runner labels eagent, eagent-docker):
# Erlang/OTP 27 as in the Dockerfile's builder, Node 20 for the actions
# (checkout), Python for ci/smoke.sh, the Docker CLI for the image job.
#   docker build -t eagent-ci:erlang27 ci/
FROM docker:27-cli AS docker-cli
FROM node:20-bookworm-slim AS node

FROM erlang:27
RUN apt-get update && apt-get install -y --no-install-recommends python3 curl ca-certificates \
    && rm -rf /var/lib/apt/lists/*
COPY --from=docker-cli /usr/local/bin/docker /usr/local/bin/docker
COPY --from=node /usr/local/bin/node /usr/local/bin/node
