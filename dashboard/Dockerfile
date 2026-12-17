# Dashboard: build SPA then run FastAPI. Context: dashboard/
FROM node:22-alpine AS spa
WORKDIR /spa
COPY spa/package.json spa/package-lock.json* ./
RUN npm config set registry https://registry.npmmirror.com \
  && npm install
COPY spa/ ./
RUN npm run build

FROM python:3.12-slim AS runtime
WORKDIR /app
ENV PIP_INDEX_URL=https://mirrors.aliyun.com/pypi/simple/ \
    PIP_TRUSTED_HOST=mirrors.aliyun.com \
    UV_INDEX_URL=https://mirrors.aliyun.com/pypi/simple/
RUN pip install --no-cache-dir uv
COPY pyproject.toml ./
COPY app ./app
RUN uv pip install --system .
COPY --from=spa /spa/dist ./spa/dist
ENV PYTHONUNBUFFERED=1
EXPOSE 8091
CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8091"]
