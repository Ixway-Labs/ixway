# Build with a runtime.tar exported by scripts/observed_runtime_export.py.
# This image contains no builder application, site-packages or credentials.
FROM scratch
ADD runtime.tar /
ENV LANG=C.UTF-8 PYTHONDONTWRITEBYTECODE=1 PYTHONNOUSERSITE=1
WORKDIR /actor
ENTRYPOINT ["/usr/local/bin/python3.11", "-I", "-S", "-B"]
