# k8sgpt-chat — EKS 클러스터 실시간 진단 챗봇

VPC 생성부터 EKS, k8sgpt-operator, Ollama(무료 로컬 LLM), 실시간 채팅 대시보드 배포까지 전 과정을 다룹니다.
Anthropic API는 크레딧 비용 문제로 최종적으로 사용하지 않았고, **Ollama를 클러스터 내부에 띄워 완전 무료로 구성**했습니다.

디렉터리 구조:
```
k8sgpt/
├── README.md
├── infra/
│   ├── cluster.yaml
│   └── iam_policy.json
├── k8sgpt/
│   ├── k8sgpt-config.yaml
│   └── ollama-deploy.yaml
├── backend/
│   ├── Dockerfile
│   ├── package.json
│   ├── server.js
│   └── deploy.sh
├── frontend/
│   ├── Dockerfile
│   ├── k8sgpt-chat.html
│   └── deploy.sh
├── manifests/
│   ├── backend-deploy.yaml
│   ├── backend-rbac.yaml
│   ├── frontend-deploy.yaml
│   └── ingress.yaml
└── docs/images/
```

---

## 0. 사전 준비

```bash
brew install awscli
aws configure

brew tap weaveworks/tap
brew install weaveworks/tap/eksctl

brew install kubectl helm
```

확인:
```bash
aws sts get-caller-identity
eksctl version
kubectl version --client
helm version
```

---

## 1. VPC + EKS 클러스터 생성

`infra/cluster.yaml`:

```yaml
apiVersion: eksctl.io/v1alpha5
kind: ClusterConfig

metadata:
  name: k8sgpt-demo
  region: ap-northeast-2
  version: "1.31"

vpc:
  cidr: "10.0.0.0/16"
  nat:
    gateway: Single

managedNodeGroups:
  - name: ng-general
    instanceType: t3.large   # Ollama CPU 추론 때문에 t3.medium(4GB)로는 부족함
    desiredCapacity: 2
    minSize: 2
    maxSize: 4
    volumeSize: 30
    privateNetworking: true
    iam:
      withAddonPolicies:
        ebs: true

iam:
  withOIDC: true   # IRSA 사용을 위해 필수
```

```bash
eksctl create cluster -f infra/cluster.yaml
aws eks update-kubeconfig --name k8sgpt-demo --region ap-northeast-2
kubectl get nodes   # 노드 2개 Ready면 정상
```

> **VPC 할당량 주의**: 리전당 VPC 기본 한도는 5개입니다. `eksctl create cluster`가 VPC 자동 생성에 실패하면 `aws ec2 describe-vpcs`로 기존 VPC 개수부터 확인하세요.
>
> **비용 주의**: 컨트롤 플레인 + t3.large 노드 2대 + NAT 게이트웨이 모두 시간당 과금됩니다. 실습 후 8단계 정리를 꼭 실행하세요.

![nodes ready](./docs/images/image.png)

---

## 2. k8sgpt-operator 설치 (Helm)

```bash
helm repo add k8sgpt https://charts.k8sgpt.ai/
helm repo update

kubectl create namespace k8sgpt

helm install release k8sgpt/k8sgpt-operator \
  -n k8sgpt \
  --set serviceAccount.create=true

kubectl get pods -n k8sgpt
```

---

## 3. AI 백엔드 결정: Anthropic API 대신 Ollama (무료)

claude.ai 구독과 API는 별도 결제 체계라 API 사용에는 크레딧 충전이 필요합니다. 완전 무료로 가기 위해 **Ollama**를 선택했습니다.

또한 K8sGPT Operator CRD는 `anthropic` 백엔드를 직접 지원하지 않습니다(`openai, deepseek, localai, azureopenai, amazonbedrock, cohere, amazonsagemaker, google, googlevertexai, customrest, ibmwatsonxai`만 지원). Ollama도 Operator CRD에 직접 없지만, **Ollama가 OpenAI 호환 API(`/v1`)를 제공**하므로 `backend: openai` + `baseUrl`로 우회 연결합니다.

### 3-1. (선택) 로컬 CLI로 먼저 테스트

```bash
brew install k8sgpt-ai/k8sgpt/k8sgpt
brew install ollama

ollama serve
ollama pull llama3.2

k8sgpt auth add --backend ollama --model llama3.2 --baseurl http://localhost:11434
k8sgpt auth default -p ollama
k8sgpt analyze --explain --backend ollama
```

![auth list](./docs/images/authlist.png)

### 3-2. Ollama를 클러스터 내부에 배포

`k8sgpt/ollama-deploy.yaml`:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ollama
  namespace: k8sgpt
spec:
  replicas: 1
  selector:
    matchLabels: { app: ollama }
  template:
    metadata:
      labels: { app: ollama }
    spec:
      containers:
        - name: ollama
          image: ollama/ollama
          env:
            - name: OLLAMA_HOST
              value: "0.0.0.0:11434"   # 기본값은 localhost 바인딩이라 Service 통한 접근이 막힘
          ports:
            - containerPort: 11434
          volumeMounts:
            - name: models
              mountPath: /root/.ollama
      volumes:
        - name: models
          emptyDir: {}   # 파드 재시작 시 모델 사라짐 (실습 수준이므로 감수)
---
apiVersion: v1
kind: Service
metadata:
  name: ollama-svc
  namespace: k8sgpt
spec:
  selector: { app: ollama }
  ports:
    - port: 11434
      targetPort: 11434
```

```bash
kubectl apply -f k8sgpt/ollama-deploy.yaml
kubectl exec -n k8sgpt deploy/ollama -- ollama pull llama3.2:1b
```

> **모델 크기 주의**: `llama3.2`(2GB, 3B) 정full 사이즈는 t3.large에서도 추론 중 OOM/EOF로 죽었습니다. **`llama3.2:1b`로 반드시 낮춰서** 사용하세요.

![ollama pull](./docs/images/llama.png)

### 3-3. K8sGPT CRD로 Ollama 연결

`k8sgpt/k8sgpt-config.yaml`:

```yaml
apiVersion: core.k8sgpt.ai/v1alpha1
kind: K8sGPT
metadata:
  name: k8sgpt-ollama
  namespace: k8sgpt
spec:
  ai:
    enabled: true
    backend: openai
    model: llama3.2:1b
    baseUrl: http://ollama-svc.k8sgpt.svc.cluster.local:11434/v1
    secret:
      name: k8sgpt-ollama-secret
      key: dummy-key
  noCache: false
  repository: ghcr.io/k8sgpt-ai/k8sgpt
  version: v0.4.36
```

Ollama는 실제 API 키가 필요 없지만 CRD가 secret 필드를 필수로 요구하므로 더미 값을 넣습니다.

```bash
kubectl create secret generic k8sgpt-ollama-secret -n k8sgpt --from-literal=dummy-key=unused
kubectl apply -f k8sgpt/k8sgpt-config.yaml
kubectl logs -n k8sgpt -l app=k8sgpt-ollama -f
```

![k8sgpt instance](./docs/images/k8sgptlist.png)
![logs](./docs/images/logs.png)

진단 결과 확인:
```bash
kubectl get results -n k8sgpt
```

![results](./docs/images/results.png)

---

## 4. 백엔드 API 배포 (실시간 진단)

`results` CRD는 30초~1분 주기 백그라운드 스캔 결과일 뿐이라, **채팅으로 명령을 치면 그 즉시 새로 진단**하려면 별도 엔드포인트가 필요합니다.

### 시행착오 요약

1. **1차: `@kubernetes/client-node`의 `Exec`(WebSocket) 클래스로 파드 안 `k8sgpt` 바이너리를 직접 실행** → RBAC도 컨테이너 이름도 다 맞는데 `Unexpected server response: 403`이 계속 발생. 이 라이브러리의 WebSocket 기반 exec 구현은 여러 프로젝트에서 유사 이슈가 보고된 알려진 불안정 지점이었습니다.
2. **최종: 컨테이너에 `kubectl` 바이너리를 직접 설치하고 `child_process.execFile`로 `kubectl exec`를 shell out** → 사람이 터미널에서 검증했던 것과 동일한 경로라 문제없이 동작.

### 4-1. `backend/server.js`

```javascript
const express = require('express');
const { execFile } = require('child_process');
const k8s = require('@kubernetes/client-node');

const app = express();
app.use(express.json());

// 리소스 조회 등 일반 REST 호출은 client-node 그대로 사용 (문제 없었음)
const kc = new k8s.KubeConfig();
kc.loadFromCluster();
const coreApi = kc.makeApiClient(k8s.CoreV1Api);

const K8SGPT_NAMESPACE = 'k8sgpt';
const K8SGPT_POD_LABEL = 'app=k8sgpt-ollama';
const K8SGPT_CONTAINER = 'k8sgpt';
const K8SGPT_BIN = '/k8sgpt';   // 셸이 없는 최소 이미지, 바이너리가 루트에 위치

const ALLOWED_FILTERS = new Set([
  'Pod', 'Deployment', 'ReplicaSet', 'StatefulSet', 'Service',
  'Ingress', 'Node', 'PersistentVolumeClaim', 'CronJob',
  'HorizontalPodAutoScaler', 'NetworkPolicy',
]);
const NAMESPACE_RE = /^[a-z0-9-]{1,63}$/;

app.get('/', (req, res) => res.status(200).send('ok'));

app.get('/api/filters', (req, res) => {
  res.json(Array.from(ALLOWED_FILTERS));
});

// 실시간 analyze 실행 — 채팅 명령이 여기로 들어옴
app.post('/api/analyze', async (req, res) => {
  const { namespace, filter } = req.body || {};

  if (namespace && !NAMESPACE_RE.test(namespace)) {
    return res.status(400).json({ error: 'invalid namespace' });
  }
  if (filter && !ALLOWED_FILTERS.has(filter)) {
    return res.status(400).json({ error: 'unsupported filter' });
  }

  try {
    const pods = await coreApi.listNamespacedPod(
      K8SGPT_NAMESPACE, undefined, undefined, undefined, undefined, K8SGPT_POD_LABEL
    );
    const podName = pods.body.items[0]?.metadata?.name;
    if (!podName) {
      return res.status(503).json({ error: 'k8sgpt instance pod not found' });
    }

    const k8sgptArgs = ['analyze', '--explain', '--output', 'json'];
    if (namespace) k8sgptArgs.push('--namespace', namespace);
    if (filter) k8sgptArgs.push('--filter', filter);

    const kubectlArgs = [
      'exec', podName,
      '-n', K8SGPT_NAMESPACE,
      '-c', K8SGPT_CONTAINER,
      '--', K8SGPT_BIN, ...k8sgptArgs,
    ];

    execFile('kubectl', kubectlArgs, { timeout: 120000, maxBuffer: 10 * 1024 * 1024 }, (err, stdout, stderr) => {
      if (err) return res.status(500).json({ error: err.message, stderr });
      try {
        res.json(JSON.parse(stdout));
      } catch {
        res.status(502).json({ error: 'failed to parse k8sgpt output', raw: stdout });
      }
    });
  } catch (err) {
    res.status(500).json({ error: err.message });
  }
});

app.listen(8080, () => console.log('backend listening on 8080'));
```

### 4-2. `backend/package.json`

```json
{
  "name": "k8sgpt-backend",
  "version": "1.0.0",
  "dependencies": {
    "express": "4.19.2",
    "@kubernetes/client-node": "0.21.0"
  }
}
```

### 4-3. `backend/Dockerfile`

```dockerfile
FROM node:20-slim

RUN apt-get update && apt-get install -y curl ca-certificates && \
    curl -LO "https://dl.k8s.io/release/v1.31.0/bin/linux/amd64/kubectl" && \
    install -o root -g root -m 0755 kubectl /usr/local/bin/kubectl && \
    rm kubectl && \
    apt-get purge -y curl && apt-get autoremove -y && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY package.json .
RUN npm install --production
COPY server.js .

# 토큰이 자동 갱신돼도 kubectl이 항상 최신 값을 읽도록 tokenFile 방식 사용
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
```

### 4-4. RBAC — `manifests/backend-rbac.yaml`

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: k8sgpt-backend
  namespace: k8sgpt
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: k8sgpt-backend-role
  namespace: k8sgpt
rules:
  - apiGroups: [""]
    resources: ["pods"]
    verbs: ["get", "list"]
  - apiGroups: [""]
    resources: ["pods/exec"]
    verbs: ["create"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: k8sgpt-backend-binding
  namespace: k8sgpt
subjects:
  - kind: ServiceAccount
    name: k8sgpt-backend
    namespace: k8sgpt
roleRef:
  kind: Role
  name: k8sgpt-backend-role
  apiGroup: rbac.authorization.k8s.io
```

### 4-5. Deployment — `manifests/backend-deploy.yaml`

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: k8sgpt-backend
  namespace: k8sgpt
spec:
  replicas: 1
  selector:
    matchLabels: { app: k8sgpt-backend }
  template:
    metadata:
      labels: { app: k8sgpt-backend }
    spec:
      serviceAccountName: k8sgpt-backend
      containers:
        - name: backend
          image: <ACCOUNT_ID>.dkr.ecr.ap-northeast-2.amazonaws.com/k8sgpt-backend:latest
          ports:
            - containerPort: 8080
---
apiVersion: v1
kind: Service
metadata:
  name: k8sgpt-backend-svc
  namespace: k8sgpt
spec:
  selector: { app: k8sgpt-backend }
  ports:
    - port: 80
      targetPort: 8080
```

> EKS 노드 IAM 역할에 `AmazonEC2ContainerRegistryPullOnly`(또는 `...ReadOnly`) 정책이 있어야 ECR 이미지를 받아올 수 있습니다.

### 4-6. 빌드 & 배포

ECR 리포지토리 생성은 최초 1회만:
```bash
aws ecr create-repository --repository-name k8sgpt-backend --region ap-northeast-2
```

이후로는 `backend/deploy.sh` 스크립트로 배포합니다 (타임스탬프 고유 태그를 매번 새로 붙여서 이미지 캐싱/미반영 문제를 원천 차단):

```bash
cd backend
./deploy.sh backend
```

```bash
kubectl apply -f ../manifests/backend-rbac.yaml
```

동작 확인:
```bash
kubectl port-forward svc/k8sgpt-backend-svc -n k8sgpt 8080:80
curl -X POST http://localhost:8080/api/analyze -H "Content-Type: application/json" -d '{"filter":"Pod"}'
```

![backend results](./docs/images/backendresults.png)

---

## 5. 채팅 프론트엔드 배포

`frontend/k8sgpt-chat.html`은 터미널 프롬프트 스타일의 채팅 UI로, `/api/analyze`를 호출해 실시간 진단 결과를 카드로 렌더링합니다.

`frontend/Dockerfile`:
```dockerfile
FROM nginx:alpine
COPY k8sgpt-chat.html /usr/share/nginx/html/index.html
```

ECR 리포지토리 생성(최초 1회):
```bash
aws ecr create-repository --repository-name k8sgpt-frontend --region ap-northeast-2
```

배포:
```bash
cd frontend
./deploy.sh frontend
kubectl apply -f ../manifests/frontend-deploy.yaml
```

---

## 6. ALB Ingress로 외부 노출

### 6-1. AWS Load Balancer Controller 설치

`ElasticLoadBalancingFullAccess` 관리형 정책은 `ec2:CreateSecurityGroup`, `elasticloadbalancing:DescribeListenerAttributes` 등 필수 권한이 빠져 있어 `FailedBuildModel`, `AccessDenied` 에러가 납니다. **반드시 공식 IAM 정책 JSON**을 써야 합니다.

```bash
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)

curl -o infra/iam_policy.json https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/main/docs/install/iam_policy.json

aws iam create-policy \
  --policy-name AWSLoadBalancerControllerIAMPolicy \
  --policy-document file://infra/iam_policy.json

eksctl create iamserviceaccount \
  --cluster k8sgpt-demo \
  --namespace kube-system \
  --name aws-load-balancer-controller \
  --attach-policy-arn arn:aws:iam::$ACCOUNT_ID:policy/AWSLoadBalancerControllerIAMPolicy \
  --approve

helm repo add eks https://aws.github.io/eks-charts
helm repo update

helm install aws-load-balancer-controller eks/aws-load-balancer-controller \
  -n kube-system \
  --set clusterName=k8sgpt-demo \
  --set serviceAccount.create=false \
  --set serviceAccount.name=aws-load-balancer-controller
```

확인:
```bash
kubectl get pods -n kube-system -l app.kubernetes.io/name=aws-load-balancer-controller
kubectl logs -n kube-system -l app.kubernetes.io/name=aws-load-balancer-controller
```
`Unauthorized`/`AccessDenied`가 없어야 정상입니다. 서비스어카운트를 재생성한 직후라면 `kubectl delete pod -n kube-system -l app.kubernetes.io/name=aws-load-balancer-controller`로 재시작해 새 토큰을 반영하세요.

### 6-2. Ingress 생성 — `manifests/ingress.yaml`

```yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: k8sgpt-ingress
  namespace: k8sgpt
  annotations:
    kubernetes.io/ingress.class: alb
    alb.ingress.kubernetes.io/scheme: internet-facing
    alb.ingress.kubernetes.io/target-type: ip
spec:
  rules:
    - http:
        paths:
          - path: /api
            pathType: Prefix
            backend:
              service:
                name: k8sgpt-backend-svc
                port: { number: 80 }
          - path: /
            pathType: Prefix
            backend:
              service:
                name: k8sgpt-frontend-svc
                port: { number: 80 }
```

```bash
kubectl apply -f manifests/ingress.yaml
kubectl get ingress -n k8sgpt   # ADDRESS 컬럼에 ALB 주소 (반영까지 2~3분)
```

![alb](./docs/images/alb.png)

브라우저에서 ALB 주소로 접속하면 채팅 대시보드가 뜹니다.

![dashboard](./docs/images/dashboard.png)
![dashboard chat](./docs/images/dashboard2.png)

---


## 7. 전체 점검 체크리스트
 
```bash
kubectl get nodes
kubectl get pods -n k8sgpt        # operator, ollama, k8sgpt-ollama, backend, frontend 전부 Running
kubectl get results -n k8sgpt
kubectl get ingress -n k8sgpt
```
 
브라우저에서 `analyze --filter Pod` 입력 → 카드 형태로 결과가 뜨면 완성입니다.
 
---
 
## 7-1. 테스트 시나리오
 
정상 상태에서는 "발견된 문제가 없습니다"만 나와서 동작 확인이 어렵습니다. 일부러 문제 있는 리소스를 배포해서 대시보드가 실제로 진단해내는 과정을 확인합니다.
 
### 시나리오 1 — ImagePullBackOff
 
존재하지 않는 이미지로 Pod를 띄워 문제를 만듭니다.
 
```bash
kubectl run broken-demo --image=nonexistent-image-xyz123 -n default
```
 
![broken pod](./docs/images/errpod.png)
 
대시보드 채팅창에서 진단 요청:
 
```
analyze --filter Pod
```
 
`ImagePullBackOff` 원인과 해결 방법이 카드로 표시됩니다.
 
![analyze result - ImagePullBackOff](./docs/images/errresult.png)
 
### 시나리오 2 — CrashLoopBackOff
 
이번엔 컨테이너가 시작 직후 종료되도록 만듭니다.
 
```bash
kubectl run crash-demo --image=busybox -n default -- sh -c "exit 1"
```
 
대시보드 채팅창에서 다시 진단 요청:
 
```
analyze --filter Pod
```
 
`broken-demo`의 `ImagePullBackOff`와 `crash-demo`의 `CrashLoopBackOff`가 함께 카드로 표시됩니다.
 
![analyze result - CrashLoopBackOff](./docs/images/errresults2.png)
 
### 정리
 
테스트용으로 만든 Pod는 진단이 끝나면 삭제합니다.
 
```bash
kubectl delete pod broken-demo crash-demo -n default
```
 
---
 
## 8. 실습 종료 후 리소스 정리 (비용 방지)
 
EKS + NAT 게이트웨이 + ALB는 켜두는 것만으로 계속 과금됩니다.
 
```bash
kubectl delete -f manifests/ingress.yaml   # ALB 먼저 삭제
eksctl delete cluster --name k8sgpt-demo   # VPC, 노드그룹, 컨트롤 플레인 전부 정리
```
 
확인:
```bash
aws ec2 describe-vpcs --filters "Name=tag:Name,Values=eksctl-k8sgpt-demo*"
aws ecr describe-repositories
```
 
ECR은 클러스터 삭제로 안 지워지니 필요 없으면 별도 삭제:
```bash
aws ecr delete-repository --repository-name k8sgpt-backend --force
aws ecr delete-repository --repository-name k8sgpt-frontend --force
```
 
---
 
## 요약 순서
 
1. `eksctl create cluster -f infra/cluster.yaml` — VPC + EKS 동시 생성
2. `helm install ... k8sgpt-operator` — operator 설치
3. Ollama를 클러스터에 배포 → `K8sGPT` CRD로 `openai` 백엔드 우회 연결
4. 백엔드(`kubectl exec` 기반 실시간 analyze) 빌드 → ECR 푸시 → 배포 (RBAC 포함)
5. 프론트엔드(채팅 UI) 빌드 → ECR 푸시 → 배포
6. ALB Ingress로 외부 노출
7. 사용 후 `eksctl delete cluster`로 정리
 