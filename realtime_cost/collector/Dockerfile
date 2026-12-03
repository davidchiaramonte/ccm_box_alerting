FROM python:3.12-slim
# Standard library only - no pip install needed.
WORKDIR /app
COPY main.py .
ENV PYTHONUNBUFFERED=1
CMD ["python", "main.py"]
