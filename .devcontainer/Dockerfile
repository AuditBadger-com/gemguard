# Ruby is installed by the feature in devcontainer.json so new patch releases
# do not depend on the Rails development image publication schedule.
FROM mcr.microsoft.com/devcontainers/base:2-trixie

ENV LANG="C.UTF-8" \
    LC_ALL="C.UTF-8"

# Ensure binding is always 0.0.0.0
# Binds the server to all IP addresses of the container, so it can be accessed from outside the container.
ENV BINDING="0.0.0.0"

USER vscode
