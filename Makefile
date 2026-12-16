NAMESPACE ?= poc
PROD_CLUSTER ?= poc-prod
DEV_CLUSTER ?= poc-dev
PROD_CONTEXT ?= kind-$(PROD_CLUSTER)
DEV_CONTEXT ?= kind-$(DEV_CLUSTER)
GITOPS_REPO ?= https://github.com/victor-ln/gitops-manifests.git
OBS_CONTEXT ?= $(DEV_CONTEXT)
INSPECT_CONTEXT ?= $(PROD_CONTEXT)
GRAFANA_CHART_VERSION ?= 15.1.0
KPS_CHART_VERSION ?= 96.3.0
TEMPO_CHART_VERSION ?= 3.2.2
LOKI_CHART_VERSION ?= 22.1.1
OTEL_COLLECTOR_CHART_VERSION ?= 0.185.0
SLOTH ?= sloth
SLOTH_VERSION ?= v0.16.0
SLO_SPECS_DIR ?= observability/slo/specs
SLO_RULES_DIR ?= observability/slo/rules

# =============================================================================
# Orquestrador do laboratório. O PROVISIONAMENTO mora aqui; a EXECUÇÃO dos
# testes foi separada para tests/Makefile (encaminhada pelos alvos test-* /
# k6-* no fim deste arquivo). Ordem de subida: ver CLAUDE.md / README.md.
# =============================================================================

all: setup-up-all

.PHONY: guard-kind-context
guard-kind-context:
	@for ctx in "$(PROD_CONTEXT)" "$(DEV_CONTEXT)" "$(OBS_CONTEXT)" "$(INSPECT_CONTEXT)"; do \
	  case "$$ctx" in \
	    kind-?*) ;; \
	    *) echo "ERRO: contexto '$$ctx' não é de um cluster kind (kind-*); nada foi executado." >&2; exit 1 ;; \
	  esac; \
	done

# Sobe a stack de INFRA na ordem de dependência. As APLICAÇÕES (argocd-app e
# podinfo) sobem pelo ArgoCD a partir do repo gitops-manifests — ver
# docs/gitops-argocd.md (bootstrap pela UI). Por isso não há mais pod-info-app-up aqui.
setup-up-all: clusters-up prod-infra-up dev-infra-up argocd-register-dev argocd-bootstrap

prod-infra-up: prod-ingress-up prod-eso-up prod-reflector-up argocd-install db-up bao-up bao-setup prod-eso-store-up metrics-server-up

dev-infra-up: dev-ingress-up dev-eso-up dev-reflector-up dev-eso-store-up dev-metrics-server-up

# -----------------------------------------------------------------------------
# Cluster (kind)
# -----------------------------------------------------------------------------
cluster-up: prod-cluster-up

clusters-up: prod-cluster-up dev-cluster-up

prod-cluster-up: guard-kind-context
	kind create cluster --config kind-prod-config.yaml --name $(PROD_CLUSTER)

dev-cluster-up: guard-kind-context
	kind create cluster --config kind-dev-config.yaml --name $(DEV_CLUSTER)

cluster-down: guard-kind-context
	kind delete cluster --name $(PROD_CLUSTER)

clusters-down: guard-kind-context
	kind delete cluster --name $(DEV_CLUSTER) || true
	kind delete cluster --name $(PROD_CLUSTER) || true

# -----------------------------------------------------------------------------
# Banco de dados (PostgreSQL — StatefulSet + PVC no namespace database)
# -----------------------------------------------------------------------------
db-up: guard-kind-context
	kubectl --context $(PROD_CONTEXT) apply -f database/
	# Aguarda o banco nascer para evitar falhas no script do OpenBao
	kubectl --context $(PROD_CONTEXT) rollout status statefulset/postgres -n database --timeout=120s

# -----------------------------------------------------------------------------
# Ingress (Traefik)
# -----------------------------------------------------------------------------
ingress-up: prod-ingress-up

prod-ingress-up: guard-kind-context
	helm repo add traefik https://traefik.github.io/charts
	helm repo update
	# Usamos hostPort=80 para que o Traefik se conecte diretamente à porta mapeada pelo Kind
	helm --kube-context $(PROD_CONTEXT) upgrade --install traefik traefik/traefik \
	  --namespace traefik-system --create-namespace \
	  --set ports.web.hostPort=80 \
	  --set ports.websecure.hostPort=443

dev-ingress-up: guard-kind-context
	helm repo add traefik https://traefik.github.io/charts
	helm repo update
	helm --kube-context $(DEV_CONTEXT) upgrade --install traefik traefik/traefik \
	  --namespace traefik-system --create-namespace \
	  --set ports.web.hostPort=80 \
	  --set ports.websecure.hostPort=443

argocd-install: guard-kind-context
	kubectl --context $(PROD_CONTEXT) create namespace argocd || true
	kubectl --context $(PROD_CONTEXT) apply -n argocd --server-side -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml
	# Aguarda os pods principais do ArgoCD subirem
	kubectl --context $(PROD_CONTEXT) wait --for=condition=Ready pod -l app.kubernetes.io/name=argocd-server -n argocd --timeout=120s

argocd-register-dev: guard-kind-context
	kubectl --context $(DEV_CONTEXT) -n kube-system create serviceaccount argocd-manager --dry-run=client -o yaml | kubectl --context $(DEV_CONTEXT) apply -f -
	kubectl --context $(DEV_CONTEXT) create clusterrolebinding argocd-manager-cluster-admin \
	  --clusterrole=cluster-admin \
	  --serviceaccount=kube-system:argocd-manager \
	  --dry-run=client -o yaml | kubectl --context $(DEV_CONTEXT) apply -f -
	DEV_TOKEN=$$(kubectl --context $(DEV_CONTEXT) -n kube-system create token argocd-manager); \
	DEV_NODE_IP=$$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' $(DEV_CLUSTER)-control-plane); \
	kubectl --context $(PROD_CONTEXT) -n argocd create secret generic cluster-$(DEV_CLUSTER) \
	  --from-literal=name=$(DEV_CLUSTER) \
	  --from-literal=server=https://$${DEV_NODE_IP}:6443 \
	  --from-literal=config="{\"bearerToken\":\"$${DEV_TOKEN}\",\"tlsClientConfig\":{\"insecure\":true}}" \
	  --dry-run=client -o yaml | kubectl --context $(PROD_CONTEXT) apply -f -
	kubectl --context $(PROD_CONTEXT) -n argocd label secret cluster-$(DEV_CLUSTER) argocd.argoproj.io/secret-type=cluster --overwrite

argocd-bootstrap: guard-kind-context
	kubectl --context $(PROD_CONTEXT) -n argocd apply -f bootstrap/argocd/argocd-cm-customizations.yaml
	kubectl --context $(PROD_CONTEXT) -n argocd apply -f bootstrap/argocd/poc-project.yaml
	kubectl --context $(PROD_CONTEXT) -n argocd apply -f bootstrap/argocd/app-root.yaml

argocd-pass: guard-kind-context
	# O ArgoCD gera uma senha inicial aleatória. Este comando extrai essa senha do cofre interno do K8s
	@echo "A senha do usuário 'admin' é:"
	@kubectl --context $(PROD_CONTEXT) -n argocd get secret argocd-initial-admin-secret -o jsonpath="{.data.password}" | base64 -d; echo ""

argocd-forward: guard-kind-context
	# Libera o acesso à interface visual do ArgoCD
	kubectl --context $(PROD_CONTEXT) port-forward svc/argocd-server -n argocd 8080:443

eso-install:
	helm repo add external-secrets https://charts.external-secrets.io
	helm repo update

prod-eso-up: guard-kind-context eso-install
	helm --kube-context $(PROD_CONTEXT) upgrade --install external-secrets external-secrets/external-secrets \
	  --namespace external-secrets --create-namespace \
	  --set installCRDs=true
	kubectl --context $(PROD_CONTEXT) -n external-secrets rollout status deployment/external-secrets --timeout=120s

dev-eso-up: guard-kind-context eso-install
	helm --kube-context $(DEV_CONTEXT) upgrade --install external-secrets external-secrets/external-secrets \
	  --namespace external-secrets --create-namespace \
	  --set installCRDs=true
	kubectl --context $(DEV_CONTEXT) -n external-secrets rollout status deployment/external-secrets --timeout=120s

prod-eso-store-up: guard-kind-context
	kubectl --context $(PROD_CONTEXT) apply -f bootstrap/external-secrets/openbao-token.yaml
	kubectl --context $(PROD_CONTEXT) apply -f bootstrap/external-secrets/store-prod.yaml

dev-eso-store-up: guard-kind-context
	kubectl --context $(DEV_CONTEXT) apply -f bootstrap/external-secrets/openbao-token.yaml
	kubectl --context $(DEV_CONTEXT) apply -f bootstrap/external-secrets/openbao-prod-endpoint-dev.yaml
	PROD_NODE_IP=$$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' $(PROD_CLUSTER)-control-plane); \
	printf '%s\n' \
	  'apiVersion: v1' \
	  'kind: Endpoints' \
	  'metadata:' \
	  '  name: openbao-prod' \
	  '  namespace: external-secrets' \
	  'subsets:' \
	  '  - addresses:' \
	  "      - ip: $${PROD_NODE_IP}" \
	  '    ports:' \
	  '      - name: http' \
	  '        port: 30200' | kubectl --context $(DEV_CONTEXT) apply -f -
	kubectl --context $(DEV_CONTEXT) apply -f bootstrap/external-secrets/store-dev.yaml

reflector-install:
	helm repo add emberstack https://emberstack.github.io/helm-charts
	helm repo update

prod-reflector-up: guard-kind-context reflector-install
	helm --kube-context $(PROD_CONTEXT) upgrade --install reflector emberstack/reflector \
	  --namespace reflector --create-namespace
	kubectl --context $(PROD_CONTEXT) apply -f bootstrap/reflector/shared-secrets.yaml

dev-reflector-up: guard-kind-context reflector-install
	helm --kube-context $(DEV_CONTEXT) upgrade --install reflector emberstack/reflector \
	  --namespace reflector --create-namespace
	kubectl --context $(DEV_CONTEXT) apply -f bootstrap/reflector/shared-secrets.yaml

# -----------------------------------------------------------------------------
# OpenBao (cofre — modo dev no namespace security)
# -----------------------------------------------------------------------------
bao-install:
	helm repo add openbao https://openbao.github.io/openbao-helm
	helm repo update

bao-up: guard-kind-context bao-install
	helm --kube-context $(PROD_CONTEXT) upgrade --install bao openbao/openbao \
	  --version 0.28.3 \
	  -f openbao/values.yaml \
	  --namespace security --create-namespace

bao-setup: guard-kind-context
	KUBE_CONTEXT=$(PROD_CONTEXT) bash openbao/setup.sh
	# Rollout status aguarda a criação real do recurso sem falhar prematuramente
	kubectl --context $(PROD_CONTEXT) rollout status deployment/bao-openbao-agent-injector -n security --timeout=120s

# -----------------------------------------------------------------------------
# Aplicações (podinfo + argocd-app): NÃO sobem por make. Quem as gerencia é o
# ArgoCD, a partir do repo gitops-manifests (bootstrap pela UI). Ver
# docs/gitops-argocd.md. Os manifestos antigos de pod-info/ migraram para lá.
# -----------------------------------------------------------------------------

# -----------------------------------------------------------------------------
# Monitoramento (InfluxDB v2 + Grafana no namespace monitoring)
# -----------------------------------------------------------------------------
monitoring-install:
	helm repo add influxdata https://helm.influxdata.com/
	helm repo add grafana-community https://grafana-community.github.io/helm-charts
	helm repo update

monitoring-up: guard-kind-context monitoring-install
	# Instala o InfluxDB v2 (cria o namespace monitoring)
	helm --kube-context $(PROD_CONTEXT) install influxdb influxdata/influxdb2 \
	  --namespace monitoring --create-namespace \
	  -f monitoring/influxdb-values.yaml

	# Provisiona o dashboard do k6 ANTES do Grafana (é montado como volume no install)
	$(MAKE) grafana-dashboard-config PROD_CONTEXT=$(PROD_CONTEXT)

	# Instala o Grafana
	helm --kube-context $(PROD_CONTEXT) install grafana grafana-community/grafana \
	  --version $(GRAFANA_CHART_VERSION) \
	  --namespace monitoring \
	  -f monitoring/grafana-values.yaml

# Cria no InfluxDB o usuário v1 que o k6 usa para gravar; a senha vem do OpenBao.
# Rode depois de 'monitoring-up' e 'bao-setup' (depende do segredo no OpenBao).
monitoring-setup: guard-kind-context grafana-dashboard-config
	KUBE_CONTEXT=$(PROD_CONTEXT) bash monitoring/setup.sh

# (Re)cria o ConfigMap com o JSON do dashboard que o Grafana provisiona via volume
grafana-dashboard-config: guard-kind-context
	kubectl --context $(PROD_CONTEXT) create configmap k6-dashboard \
	  --from-file=grafana-k6-dashboard.json=monitoring/grafana-k6-dashboard.json \
	  -n monitoring --dry-run=client -o yaml | kubectl --context $(PROD_CONTEXT) apply -f -

monitoring-forward-grafana: guard-kind-context
	# Abre a porta do Grafana para você acessar no navegador (localhost:3000)
	kubectl --context $(PROD_CONTEXT) port-forward svc/grafana 3000:80 -n monitoring

.PHONY: obs-install obs-up obs-metrics-up obs-traces-up obs-logs-up obs-collector-up obs-alerting-up obs-grafana-up obs-down obs-alerting-down obs-grafana-down obs-status obs-alerting-logs obs-forward-grafana obs-forward-prometheus obs-forward-alertmanager slo-sloth-version slo-generate slo-check

obs-install:
	helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
	helm repo add grafana-community https://grafana-community.github.io/helm-charts
	helm repo add open-telemetry https://open-telemetry.github.io/opentelemetry-helm-charts
	helm repo update prometheus-community grafana-community open-telemetry

obs-up: obs-install obs-metrics-up obs-traces-up obs-logs-up obs-collector-up obs-alerting-up obs-grafana-up

obs-metrics-up: guard-kind-context obs-install
	helm --kube-context $(OBS_CONTEXT) upgrade --install kps prometheus-community/kube-prometheus-stack \
	  --version $(KPS_CHART_VERSION) \
	  --namespace observability --create-namespace \
	  -f observability/kube-prometheus-stack-values.yaml \
	  --wait --timeout 10m

obs-traces-up: guard-kind-context obs-install
	helm --kube-context $(OBS_CONTEXT) upgrade --install tempo grafana-community/tempo \
	  --version $(TEMPO_CHART_VERSION) \
	  --namespace observability --create-namespace \
	  -f observability/tempo-values.yaml

obs-logs-up: guard-kind-context obs-install
	helm --kube-context $(OBS_CONTEXT) upgrade --install loki grafana-community/loki \
	  --version $(LOKI_CHART_VERSION) \
	  --namespace observability --create-namespace \
	  -f observability/loki-values.yaml

obs-collector-up: guard-kind-context obs-install
	helm --kube-context $(OBS_CONTEXT) upgrade --install otel-collector open-telemetry/opentelemetry-collector \
	  --version $(OTEL_COLLECTOR_CHART_VERSION) \
	  --namespace observability --create-namespace \
	  -f observability/otel-collector-values.yaml

obs-alerting-up: guard-kind-context
	kubectl --context $(OBS_CONTEXT) apply -k observability/alerting
	kubectl --context $(OBS_CONTEXT) apply -k observability/slo
	kubectl --context $(OBS_CONTEXT) -n observability rollout status deployment/alert-receiver --timeout=120s

obs-alerting-down: guard-kind-context
	kubectl --context $(OBS_CONTEXT) delete -k observability/slo --ignore-not-found
	kubectl --context $(OBS_CONTEXT) delete -k observability/alerting --ignore-not-found

obs-alerting-logs: guard-kind-context
	kubectl --context $(OBS_CONTEXT) -n observability logs -f deployment/alert-receiver

slo-sloth-version:
	@v="$$($(SLOTH) version 2>/dev/null)"; \
	if [ "$$v" != "$(SLOTH_VERSION)" ]; then \
	  echo "ERRO: '$(SLOTH)' responde versão '$$v'; as regras versionadas são geradas com o Sloth $(SLOTH_VERSION)." >&2; exit 1; \
	fi

slo-generate: slo-sloth-version
	$(SLOTH) generate --no-log -i $(SLO_SPECS_DIR) -o $(SLO_RULES_DIR)

slo-check: slo-sloth-version
	@tmp="$$(mktemp -d)"; trap 'rm -rf "$$tmp"' EXIT; \
	$(SLOTH) validate --no-log -i $(SLO_SPECS_DIR) || exit 1; \
	$(SLOTH) generate --no-log -i $(SLO_SPECS_DIR) -o "$$tmp" || exit 1; \
	if diff -ru $(SLO_RULES_DIR) "$$tmp"; then \
	  echo "OK: $(SLO_RULES_DIR) está em dia com $(SLO_SPECS_DIR)."; \
	else \
	  echo "ERRO: regras de SLO desatualizadas; rode 'make slo-generate' e versione o resultado." >&2; exit 1; \
	fi

obs-grafana-up: guard-kind-context obs-install
	kubectl --context $(OBS_CONTEXT) create namespace monitoring --dry-run=client -o yaml | kubectl --context $(OBS_CONTEXT) apply -f -
	kubectl --context $(OBS_CONTEXT) create configmap k6-dashboard \
	  --from-file=grafana-k6-dashboard.json=monitoring/grafana-k6-dashboard.json \
	  -n monitoring --dry-run=client -o yaml | kubectl --context $(OBS_CONTEXT) apply -f -
	helm --kube-context $(OBS_CONTEXT) upgrade --install grafana grafana-community/grafana \
	  --version $(GRAFANA_CHART_VERSION) \
	  --namespace monitoring \
	  -f monitoring/grafana-values.yaml \
	  -f observability/grafana-values.yaml
	kubectl --context $(OBS_CONTEXT) apply -k observability/dashboards

obs-down: guard-kind-context obs-grafana-down obs-alerting-down
	helm --kube-context $(OBS_CONTEXT) uninstall otel-collector --namespace observability --ignore-not-found
	helm --kube-context $(OBS_CONTEXT) uninstall loki --namespace observability --ignore-not-found
	helm --kube-context $(OBS_CONTEXT) uninstall tempo --namespace observability --ignore-not-found
	helm --kube-context $(OBS_CONTEXT) uninstall kps --namespace observability --ignore-not-found
	kubectl --context $(OBS_CONTEXT) -n observability delete secret kps-admission --ignore-not-found
	kubectl --context $(OBS_CONTEXT) -n observability delete pvc storage-loki-0 storage-tempo-0 prometheus-kps-db-prometheus-kps-0 --ignore-not-found

obs-grafana-down: guard-kind-context obs-install
	kubectl --context $(OBS_CONTEXT) delete -k observability/dashboards --ignore-not-found
	if helm --kube-context $(OBS_CONTEXT) status grafana --namespace monitoring >/dev/null 2>&1; then \
	  helm --kube-context $(OBS_CONTEXT) upgrade grafana grafana-community/grafana \
	    --version $(GRAFANA_CHART_VERSION) \
	    --namespace monitoring \
	    -f monitoring/grafana-values.yaml; \
	fi

obs-status: guard-kind-context
	kubectl --context $(OBS_CONTEXT) get pods,pvc -n observability
	kubectl --context $(OBS_CONTEXT) get pods -n monitoring

obs-forward-grafana: guard-kind-context
	kubectl --context $(OBS_CONTEXT) port-forward svc/grafana 3000:80 -n monitoring

obs-forward-prometheus: guard-kind-context
	kubectl --context $(OBS_CONTEXT) port-forward svc/kps-prometheus 9090:9090 -n observability

obs-forward-alertmanager: guard-kind-context
	kubectl --context $(OBS_CONTEXT) port-forward svc/kps-alertmanager 9093:9093 -n observability

# -----------------------------------------------------------------------------
# Metrics Server (OBRIGATÓRIO antes do HPA calcular utilização de CPU)
# -----------------------------------------------------------------------------
metrics-server-install:
	helm repo add metrics-server https://kubernetes-sigs.github.io/metrics-server/
	helm repo update

metrics-server-up: guard-kind-context metrics-server-install
	helm --kube-context $(PROD_CONTEXT) upgrade --install metrics-server metrics-server/metrics-server \
	  -n kube-system \
	  --set args={--kubelet-insecure-tls}

dev-metrics-server-up: guard-kind-context metrics-server-install
	helm --kube-context $(DEV_CONTEXT) upgrade --install metrics-server metrics-server/metrics-server \
	  -n kube-system \
	  --set args={--kubelet-insecure-tls}

# -----------------------------------------------------------------------------
# Observação / atalhos de inspeção
# -----------------------------------------------------------------------------
watch-pod-info: guard-kind-context
	watch kubectl --context $(PROD_CONTEXT) get pods -n prod-apps

list-pods: guard-kind-context
	kubectl --context $(INSPECT_CONTEXT) get pods -n $(NAMESPACE)

top-pods: guard-kind-context
	kubectl --context $(INSPECT_CONTEXT) get pods -n $(NAMESPACE)

hpa-pods: guard-kind-context
	kubectl --context $(INSPECT_CONTEXT) get hpa -n $(NAMESPACE)

top-hpa-pods: guard-kind-context
	kubectl --context $(INSPECT_CONTEXT) get pods,hpa -n $(NAMESPACE)

watch-all: guard-kind-context
	watch kubectl --context $(INSPECT_CONTEXT) get pods,hpa,jobs -n $(NAMESPACE)

# -----------------------------------------------------------------------------
# Testes — encaminhados para tests/Makefile (mantém os comandos documentados).
# Variáveis de linha de comando (ex.: NAMESPACE=foo, ESPERA=90) propagam ao
# sub-make automaticamente.
# -----------------------------------------------------------------------------
.PHONY: test test-db-pvc test-bao-rotation watch-bao-rotation k6-config run-k6-tests clean-k6-tests run-k6-slo clean-k6-slo
test test-db-pvc test-bao-rotation watch-bao-rotation k6-config run-k6-tests clean-k6-tests run-k6-slo clean-k6-slo: guard-kind-context
	$(MAKE) -C tests $@ PROD_CONTEXT=$(PROD_CONTEXT) OBS_CONTEXT=$(OBS_CONTEXT)
