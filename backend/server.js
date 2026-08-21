const express = require('express');
const { execFile } = require('child_process');
const k8s = require('@kubernetes/client-node');

const app = express();
app.use(express.json());

// Pod 목록 조회 등 일반 REST 호출은 기존 client-node로 그대로 사용 (문제 없었음)
const kc = new k8s.KubeConfig();
kc.loadFromCluster();
const coreApi = kc.makeApiClient(k8s.CoreV1Api);

const K8SGPT_NAMESPACE = 'k8sgpt';
const K8SGPT_POD_LABEL = 'app=k8sgpt-ollama';
const K8SGPT_CONTAINER = 'k8sgpt';
const K8SGPT_BIN = '/k8sgpt';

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

// 실시간 analyze 실행 — kubectl exec를 그대로 shell out (검증된 방식)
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
      if (err) {
        return res.status(500).json({ error: err.message, stderr });
      }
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