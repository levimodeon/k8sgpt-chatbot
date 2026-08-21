#!/usr/bin/env bash
# deploy.sh — 코드 수정 후 확실하게 새 이미지로 재배포하는 스크립트
#
# 사용법:
#   ./deploy.sh backend
#   ./deploy.sh frontend
#
# 매 실행마다 타임스탬프 태그를 새로 붙여서 push하기 때문에
# ":latest" 캐싱/재사용 문제가 원천적으로 발생하지 않습니다.

set -euo pipefail

TARGET="${1:-}"
if [[ "$TARGET" != "backend" && "$TARGET" != "frontend" ]]; then
  echo "사용법: $0 [backend|frontend]"
  exit 1
fi

NAMESPACE="k8sgpt"
REGION="ap-northeast-2"
REPO_NAME="k8sgpt-${TARGET}"
DEPLOYMENT_NAME="k8sgpt-${TARGET}"
LABEL_SELECTOR="app=k8sgpt-${TARGET}"
CONTAINER_NAME="${TARGET}"
TAG="$(date +%Y%m%d%H%M%S)"

echo "=== [$TARGET] 배포 시작 (tag: $TAG) ==="

# 0. 현재 디렉토리 확인 — Dockerfile이 없으면 즉시 중단 (엉뚱한 폴더 빌드 방지)
if [[ ! -f "./Dockerfile" ]]; then
  echo "!! 현재 디렉토리에 Dockerfile이 없습니다: $(pwd)"
  echo "!! $TARGET 디렉토리로 이동한 뒤 다시 실행하세요."
  exit 1
fi

# 1. 소스 파일 내용 확인 (backend일 때만 핵심 라우트 존재 여부 검증)
if [[ "$TARGET" == "backend" ]]; then
  if [[ ! -f "./server.js" ]]; then
    echo "!! server.js가 현재 디렉토리에 없습니다."
    exit 1
  fi
  if ! grep -q "api/analyze" ./server.js; then
    echo "!! server.js에 /api/analyze 라우트가 없습니다. 최신 파일이 맞는지 확인하세요."
    exit 1
  fi
  DUPLICATE_COUNT=$(grep -c "require('express')" ./server.js || true)
  if [[ "$DUPLICATE_COUNT" -ne 1 ]]; then
    echo "!! server.js에 require('express')가 ${DUPLICATE_COUNT}번 등장합니다 (1번이어야 정상)."
    exit 1
  fi
  echo "-- server.js 검증 통과"
fi

# 2. ECR 정보 계산
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
REPO="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com/${REPO_NAME}"
FULL_TAG="${REPO}:${TAG}"

echo "-- 대상 리포지토리: $REPO"

# 3. ECR 로그인
aws ecr get-login-password --region "$REGION" | docker login --username AWS --password-stdin "$REPO" > /dev/null

# 4. 캐시 없이 amd64로 빌드
echo "-- 빌드 중 (--no-cache, linux/amd64)..."
docker build --no-cache --platform linux/amd64 -t "$FULL_TAG" .

# 5. push
echo "-- push 중..."
docker push "$FULL_TAG"

# 6. Deployment 이미지 교체 (새 태그이므로 반드시 새 파드가 뜸)
echo "-- Deployment 이미지 갱신 중..."
kubectl set image "deployment/${DEPLOYMENT_NAME}" "${CONTAINER_NAME}=${FULL_TAG}" -n "$NAMESPACE"

# 7. 재배포 완료까지 대기
echo "-- rollout 대기 중..."
kubectl rollout status "deployment/${DEPLOYMENT_NAME}" -n "$NAMESPACE" --timeout=180s

# 8. 새 파드가 실제로 새 이미지를 쓰는지 검증
NEW_IMAGE_ID=$(kubectl get pod -n "$NAMESPACE" -l "$LABEL_SELECTOR" -o jsonpath='{.items[0].status.containerStatuses[0].imageID}')
echo "-- 배포된 Image ID: $NEW_IMAGE_ID"

if [[ "$TARGET" == "backend" ]]; then
  echo "-- 파드 내부 코드 재확인..."
  kubectl exec -n "$NAMESPACE" "deployment/${DEPLOYMENT_NAME}" -- grep -q "api/analyze" /app/server.js \
    && echo "-- /api/analyze 라우트 확인됨" \
    || { echo "!! 파드 안에 /api/analyze가 없습니다. 배포 실패."; exit 1; }
fi

echo "=== [$TARGET] 배포 완료 (tag: $TAG) ==="