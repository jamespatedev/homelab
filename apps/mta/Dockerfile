FROM python:3.12.16-slim@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016
RUN pip install --no-cache-dir gtfs-realtime-bindings==1.0.0 paho-mqtt==2.2.0 requests==2.34.2
COPY mta.py /app/mta.py
ENV PYTHONUNBUFFERED=1
CMD ["python3", "/app/mta.py"]
