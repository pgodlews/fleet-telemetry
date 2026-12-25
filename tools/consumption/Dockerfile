FROM python:3.12-slim-bookworm
ARG TERRAIN=0
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 OPENBLAS_NUM_THREADS=1 NUMBA_CACHE_DIR=/tmp/numba HOME=/tmp
WORKDIR /app
RUN pip install --no-cache-dir 'psycopg[binary]==3.2.13' 'numpy==2.2.6' && \
    if [ "$TERRAIN" = 1 ]; then pip install --no-cache-dir 'neve==0.7.2' 'pyproj==3.7.2'; fi
COPY worker.py model.py ./
USER 65534:65534
CMD ["python", "worker.py"]
