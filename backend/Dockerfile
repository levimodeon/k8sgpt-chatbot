FROM node:20-slim

# kubectl 설치
RUN apt-get update && apt-get install -y curl ca-certificates && \
    curl -LO "https://dl.k8s.io/release/v1.31.0/bin/linux/amd64/kubectl" && \
    install -o root -g root -m 0755 kubectl /usr/local/bin/kubectl && \
    rm kubectl && \
    apt-get purge -y curl && apt-get autoremove -y && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY package.json .
RUN npm install --production
COPY server.js .

# 서비스어카운트 토큰을 매번 파일에서 새로 읽는 kubeconfig
# (토큰이 자동 갱신돼도 kubectl이 항상 최신 값을 읽음)
RUN mkdir -p /root/.kube && cat > /root/.kube/config << 'EOF'
apiVersion: v1
kind: Config
clusters:
  - name: in-cluster
    cluster:
      server: https://kubernetes.default.svc
      certificate-authority: /var/run/secrets/kubernetes.io/serviceaccount/ca.crt
users:
  - name: sa
    user:
      tokenFile: /var/run/secrets/kubernetes.io/serviceaccount/token
contexts:
  - name: in-cluster
    context:
      cluster: in-cluster
      user: sa
      namespace: k8sgpt
current-context: in-cluster
EOF

EXPOSE 8080
CMD ["node", "server.js"]