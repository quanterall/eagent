# x402 demo services for eagent (shop, facilitator, wallet). Local only:
# no ports are published; eagent reaches it on the network eagent-x402.
FROM python:3.12-slim
RUN pip install --no-cache-dir eth-account==0.14.0 && useradd -r -u 10402 x402
COPY x402_demo.py /app/x402_demo.py
USER x402
ENV X402_SHOP_URL=http://x402-demo:8401
CMD ["python3", "-u", "/app/x402_demo.py"]
