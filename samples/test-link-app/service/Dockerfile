# Horta do Bairro service. Build from samples/test-link-app so the seed file is in the image:
#   docker build -f service/Dockerfile -t horta-service .
FROM public.ecr.aws/docker/library/python:3.12-slim
WORKDIR /app
COPY service/requirements.txt ./
RUN pip install --no-cache-dir -r requirements.txt
COPY service/api.py service/app.py service/cache.py service/health.py ./
COPY seed/data.json seed/data.json
ENV PYTHONUNBUFFERED=1 PORT=8080
EXPOSE 8080
USER nobody
CMD ["python", "app.py"]
