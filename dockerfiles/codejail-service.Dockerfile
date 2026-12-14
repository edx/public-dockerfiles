# Usage:
#
# - Listens on port 8080 internally
# - Set environment variable `DJANGO_SETTINGS_MODULE`, e.g. to
#   `codejail_service.settings.production` or `codejail_service.settings.devstack`
# - Must be run with UID and GID $APP_UID_GID, if setting this explicitly in the
#   container execution.
#
# Terminology notes:
#
# - This Dockerfile is for the codejail-service, a wrapper around the codejail
#   *library*. When used in isolation, "codejail" usually refers to the library.
# - "Sandbox" refers to the secured execution environment for user-submitted
#   code, not to the sandbox deployment environments used for debugging. This
#   matches the codejail library's own terminology.

##### Sandbox requirements #####

# The sandbox's locked requirements (a uv project: pyproject.toml and uv.lock) are
# fetched from a git repo and directory. The build context is usually empty, so
# they can't be copied in as local files.
#
# To use a local copy instead (for example to test a change before merging), pass
# `--build-context sandbox-reqs=<directory>` to `docker build`; that replaces
# this stage.
FROM scratch AS sandbox-reqs

# Repo and revision containing the requirements. When building an image to deploy, use a commit hash for the
# revision so the sandbox libraries are pinned (as for CODEJAIL_SERVICE_VERSION).
ARG SANDBOX_REQS_REPO=edx/public-dockerfiles
ARG SANDBOX_REQS_VERSION=main
# Directory in that repo. This must be coordinated with SANDBOX_PY_VER in the
# app stage, as each lockfile is for a specific Python version.
ARG SANDBOX_REQS_DIR=codejail-sandbox/py38
ADD https://github.com/${SANDBOX_REQS_REPO}.git#${SANDBOX_REQS_VERSION}:${SANDBOX_REQS_DIR} /


##### App #####

FROM ubuntu:noble AS app


##### Defaults and config #####

# GitHub org/repo containing the webapp
ARG CODEJAIL_SERVICE_REPO=openedx/codejail-service

# Revision of CODEJAIL_SERVICE_REPO, ideally a commit hash
ARG CODEJAIL_SERVICE_VERSION=main

# Python version for webapp
ARG APP_PY_VER=3.12

# Version of uv, used to install the webapp's dependencies from its lockfile
ARG UV_VERSION=0.13.12

# See codejail-service deployment and configuration docs for why we need to select
# a UID/GID that is unlikely to collide with anything on the host. (Short answer:
# RLIMIT_NPROC UID-global usage pool, and Docker not isolating UIDs.)
#
# Selected via: python3 -c 'import random; print(random.randrange(3000, 2 ** 31))'
ARG APP_UID=206593644
# Use the same group ID as the user ID for convenience.
ARG APP_GID=$APP_UID

# Python version for sandboxed executions. This must be coordinated with
# `SANDBOX_REQS_DIR` (see the sandbox-reqs stage above), which holds the
# lockfile for the libraries installed into the sandbox.
ARG SANDBOX_PY_VER=3.8


##### Base app installation #####

# Internal variables

ENV DEBIAN_FRONTEND=noninteractive
ARG APT_INSTALL="apt-get install --quiet --yes --no-install-recommends"

# The codejail library specifies a certain structure to how the sandboxing is
# performed. (See the documentation in the codejail library README:
# https://github.com/openedx/codejail).
#
# Some of this structure can be changed, and some cannot. Any changes that are
# possible will also need to be coordinated with changes to the apparmor profile
# as well as to the `CODE_JAIL` Django settings. Accordingly, it's best to just
# *avoid* making changes to this part.

# The location of the virtualenv that code executions in the sandbox will use.
# This is a critical path, as SAND_VENV/bin/python is what is targeted by the
# AppArmor confinement. It must also match the Django setting
# `CODE_JAIL.python_bin`. The codejail docs refer to this as `<SANDENV>`.
ARG SAND_VENV=/sandbox/venv
# The user account that will run code executions, described just as "the sandbox
# user" in codejail docs. This needs to match the Django setting
# `CODE_JAIL.user` and the sudoers file.
ARG SAND_USER=sandbox
# Same situation as for APP_UID
ARG SAND_UID=349590265
ARG SAND_GID=$SAND_UID
# The user account that runs the regular web app, described in codejail docs as
# `<SANDBOX_CALLER>`. Needs to match the sudoers file.
ARG APP_USER=app

# The codejail-service API tests check for the visibility of this environment
# variable from the sandbox. (It should not be visible.) This helps test for
# environment leakage into the sandbox.
ENV CJS_TEST_ENV_LEAKAGE=yes

# Packages installed:
#
# - language-pack-en, locales: Ubuntu locale support so that system utilities
#   have a consistent language and time zone.
# - sudo: Web user (`APP_USER`) needs to be able to sudo as `SAND_USER`
# - python*: Specific versions of Python -- the service runs with a recent version, but
#   the sandboxed code will usually need a different (older) version. This is also why
#   we need to pull in the deadsnakes PPA.
# - python*-dev: Header files for python extensions, required by many source wheels
# - python*-venv: Allow creation of virtualenvs
#
# We also have to do a bit of bootstrapping here installing the
# `software-properties-common` package gives us `add-apt-repository`, which
# allows us to add the deadsnakes PPA more easily (that is, without messing
# about with repository keys).
RUN apt-get update && \
  ${APT_INSTALL} software-properties-common && \
  add-apt-repository ppa:deadsnakes/ppa && \
  ${APT_INSTALL} \
    language-pack-en locales sudo \
    python${APP_PY_VER} python${APP_PY_VER}-dev python${APP_PY_VER}-venv \
    python${SANDBOX_PY_VER} python${SANDBOX_PY_VER}-venv \
    # If you add a package, please add a comment above explaining why it is needed!
  && \
  rm -rf /var/lib/apt/lists/*

RUN locale-gen en_US.UTF-8
ENV LANG=en_US.UTF-8
ENV LANGUAGE=en_US:en
ENV LC_ALL=en_US.UTF-8

# We'll build the virtualenv and pre-compile Python as root, but switch to app user
# for actually running the application.
RUN groupadd --gid $APP_GID $APP_USER
RUN useradd --no-create-home --shell /bin/false --uid $APP_UID --gid $APP_GID $APP_USER

# Cloning git repo
ADD https://github.com/${CODEJAIL_SERVICE_REPO}.git#${CODEJAIL_SERVICE_VERSION} /app

WORKDIR /app

# Make uv install into /venv, using the system Python rather than downloading one
ENV UV_PROJECT_ENVIRONMENT=/venv
ENV UV_PYTHON_DOWNLOADS=never

RUN python${APP_PY_VER} -m venv /venv && \
  /venv/bin/pip install uv==${UV_VERSION}


##### Sandbox environment #####

# Codejail executions will be run under this user's account.
RUN groupadd --gid $SAND_GID $SAND_USER
RUN useradd --no-create-home --shell /bin/false --uid $SAND_UID --gid $SAND_GID $SAND_USER

# We need to use --copies so that there is a distinct Python
# executable to confine.
RUN mkdir -p ${SAND_VENV}
RUN python${SANDBOX_PY_VER} -m venv --clear --copies ${SAND_VENV}

# Install the Python libraries used by the sandbox, from its lockfile.
# --inexact leaves pip in place; the sandbox virtualenv is not managed by the
# lockfile beyond the libraries it lists.
COPY --from=sandbox-reqs / /tmp/sand-deps
# --compile-bytecode: the sandbox cannot write .pyc files (python runs with -B), so compile them here.
RUN UV_PROJECT_ENVIRONMENT=${SAND_VENV} /venv/bin/uv sync --locked --inexact --no-cache --compile-bytecode --project /tmp/sand-deps && \
  rm -rf /tmp/sand-deps

# Sudoers config as specified by codejail's docs.
# - `find` is used in sandbox cleanup
# - `pkill` is used to terminate overlong execution
RUN { \
  echo "${APP_USER} ALL=(${SAND_USER}) SETENV:NOPASSWD:${SAND_VENV}/bin/python"; \
  echo "${APP_USER} ALL=(${SAND_USER}) SETENV:NOPASSWD:/usr/bin/find"; \
  echo "${APP_USER} ALL=(ALL) NOPASSWD:/usr/bin/pkill"; \
} > /etc/sudoers.d/01-sandbox


##### Default run config #####

# Set up virtualenv for any additional commands. This isn't just for developers
# -- it allows an entry command into the Dockerfile to be run without the caller
# knowing where the virtualenv is located.
ENV PATH="/venv/bin:$PATH"


##### Development target #####

FROM app AS dev

# Developers will want some additional packages for interactive debugging.
RUN apt-get update && \
  ${APT_INSTALL} make less nano emacs-nox && \
  rm -rf /var/lib/apt/lists/*

# --inexact keeps pip and uv, which are not in the service's lockfile
RUN /venv/bin/uv sync --locked --group dev --inexact --no-cache
RUN python${APP_PY_VER} -m compileall /venv /app


##### Production target #####

FROM app AS prod

# --inexact keeps pip and uv, which are not in the service's lockfile
RUN /venv/bin/uv sync --locked --no-dev --inexact --no-cache
RUN python${APP_PY_VER} -m compileall /venv /app

# Drop to unprivileged user for running service
USER ${APP_USER}
