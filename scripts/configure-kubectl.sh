#!/usr/bin/env bash
# Configure local kubectl credentials for the GKE CPU inference cluster.
set -euo pipefail

PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null || echo "your-gcp-project-id")}"
ZONE="${ZONE:-us-west4-a}"
CLUSTER_NAME="${CLUSTER_NAME:-llm-d-cpu-lab}"

echo "[kubectl] Fetching credentials for cluster=${CLUSTER_NAME} in zone=${ZONE} (project=${PROJECT_ID})..."
gcloud container clusters get-credentials "${CLUSTER_NAME}" \
  --zone="${ZONE}" \
  --project="${PROJECT_ID}"

echo "[kubectl] Verifying cluster nodes..."
kubectl get nodes -o wide
