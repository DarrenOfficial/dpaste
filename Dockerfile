# ---------------------------------------------------------------------------
# Static files stage: compile the CSS and JS. Nothing of Node reaches runtime.
# ---------------------------------------------------------------------------
# Its output is the same for every platform, so it is not built under emulation.
FROM --platform=$BUILDPLATFORM node:24 AS staticfiles

ARG BUILD_EXTRAS=production

WORKDIR /app
COPY package.json package-lock.json Makefile ./
RUN if [ "$BUILD_EXTRAS" = "dev" ]; then npm install --ignore-scripts; else npm ci --ignore-scripts; fi

COPY client/ client/
RUN mkdir -p dpaste/static && make css js

# ---------------------------------------------------------------------------
# Build stage: resolve dependencies into an isolated virtualenv.
# ---------------------------------------------------------------------------
FROM dhi.io/python:3.14-dev AS build

ARG BUILD_EXTRAS=production

ENV PYTHONDONTWRITEBYTECODE=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PIP_NO_CACHE_DIR=1 \
    PATH=/opt/venv/bin:$PATH

# No pip in the virtualenv, it would only end up in the runtime image.
RUN python -m venv --without-pip /opt/venv

WORKDIR /app
COPY pyproject.toml README.md LICENSE ./
COPY dpaste/__init__.py dpaste/
RUN pip --python /opt/venv/bin/python install -e ".[${BUILD_EXTRAS}]"

COPY --from=staticfiles /app/dpaste/static/ dpaste/static/
COPY . .
RUN PORT= python manage.py collectstatic --noinput \
    && python -m compileall -q dpaste \
    && mkdir -p /data

# ---------------------------------------------------------------------------
# Runtime stage: distroless, non-root, no shell, no package manager.
# ---------------------------------------------------------------------------
FROM dhi.io/python:3.14 AS runtime

ENV PATH=/opt/venv/bin:$PATH \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PORT=8000 \
    DATABASE_URL=sqlite:////data/dpaste.sqlite

# uWSGI reads the Content-Type of static files from here, the DHI images lack it.
COPY --from=staticfiles /etc/mime.types /etc/mime.types
COPY --from=build /opt/venv /opt/venv
COPY --from=build /app /app
COPY --from=build --chown=65532:65532 /data /data

WORKDIR /app
USER 65532:65532
EXPOSE 8000
VOLUME ["/data"]

# Exec-form check: the runtime image has no shell or curl. Any answer below 500 is healthy, as
# Django answers 400 if ALLOWED_HOSTS is set without 127.0.0.1.
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
    CMD ["python", "-c", "import http.client, os, sys; c = http.client.HTTPConnection('127.0.0.1', int(os.environ['PORT']), timeout=4); c.request('GET', '/'); sys.exit(c.getresponse().status >= 500)"]

# Migrate, then replace this process with the web server.
CMD ["python", "-c", "import os, subprocess; subprocess.run(['python', 'manage.py', 'migrate', '--noinput'], check=True); os.execlp('python', 'python', 'manage.py', 'pyuwsgi', '--http=:' + os.environ['PORT'])"]
