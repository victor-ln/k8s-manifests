NAMESPACE ?= prod-apps
PROD_CLUSTER ?= poc-prod
PROD_CONTEXT ?= kind-$(PROD_CLUSTER)
DEV_CLUSTER ?= poc-dev
OBS_CONTEXT ?= kind-$(DEV_CLUSTER)
PODINFO_URL ?= http://podinfo.poc.svc.cluster.local:9898
ERROR_PCT ?= 20
DELAY_PCT ?= 0
DELAY_S ?= 1
RATE ?= 10
DURATION ?= 15m

# =============================================================================
# Execução dos testes do laboratório. Pode ser chamado direto (make -C tests …)
# ou pelos alvos encaminhados do Makefile raiz. Os caminhos são relativos a
# tests/ — os scripts resolvem suas próprias dependências (lib.sh) via $0.
# =============================================================================

# Suíte determinística: persistência do PVC + revogação de credencial do OpenBao
test: test-db-pvc test-bao-rotation

guard-kind-context:
	@for ctx in "$(PROD_CONTEXT)" "$(OBS_CONTEXT)"; do \
	  case "$$ctx" in \
	    kind-?*) ;; \
	    *) echo "ERRO: contexto '$$ctx' não é de um cluster kind (kind-*); nada foi executado." >&2; exit 1 ;; \
	  esac; \
	done

# -----------------------------------------------------------------------------
# Persistência do banco (caos no PVC do StatefulSet)
# -----------------------------------------------------------------------------
test-db-pvc: guard-kind-context
	KUBE_CONTEXT=$(PROD_CONTEXT) bash db/test-pvc.sh

# -----------------------------------------------------------------------------
# Credenciais dinâmicas do OpenBao (rotação / revogação)
# Ambos encurtam o TTL (30s/1m) e restauram o canônico (1h/24h) ao sair.
# -----------------------------------------------------------------------------
test-bao-rotation: guard-kind-context
	KUBE_CONTEXT=$(PROD_CONTEXT) bash bao/test-rotation.sh

watch-bao-rotation: guard-kind-context
	KUBE_CONTEXT=$(PROD_CONTEXT) bash bao/watch-rotation.sh

# -----------------------------------------------------------------------------
# Carga (k6 → InfluxDB)
# -----------------------------------------------------------------------------
# Cria o ConfigMap k6-script a partir do spike.js (rode antes de run-k6-tests)
k6-config: guard-kind-context
	kubectl --context $(PROD_CONTEXT) create configmap k6-script --from-file=k6/spike.js -n $(NAMESPACE) --dry-run=client -o yaml | kubectl --context $(PROD_CONTEXT) apply -f -

# O Job usa generateName, então cada run cria um Job novo (k6-load-test-xxxxx).
# Por isso usamos 'create' (não 'apply', que exige nome fixo).
run-k6-tests: guard-kind-context
	kubectl --context $(PROD_CONTEXT) create -f k6/01-job.yaml

# Remove todas as execuções de carga (Jobs e pods) do k6
clean-k6-tests: guard-kind-context
	kubectl --context $(PROD_CONTEXT) delete jobs -l app=k6-load-test -n $(NAMESPACE)

run-k6-slo: guard-kind-context
	kubectl --context $(OBS_CONTEXT) -n observability delete job k6-slo --ignore-not-found --cascade=foreground --wait=true
	kubectl --context $(OBS_CONTEXT) -n observability create configmap k6-slo-script --from-file=k6/slo-burn.js --dry-run=client -o yaml | kubectl --context $(OBS_CONTEXT) apply -f -
	kubectl --context $(OBS_CONTEXT) -n observability create configmap k6-slo-params \
	  --from-literal=TARGET_URL=$(PODINFO_URL) \
	  --from-literal=ERROR_PCT=$(ERROR_PCT) \
	  --from-literal=DELAY_PCT=$(DELAY_PCT) \
	  --from-literal=DELAY_S=$(DELAY_S) \
	  --from-literal=RATE=$(RATE) \
	  --from-literal=DURATION=$(DURATION) \
	  --dry-run=client -o yaml | kubectl --context $(OBS_CONTEXT) apply -f -
	kubectl --context $(OBS_CONTEXT) apply -f k6/02-slo-job.yaml

clean-k6-slo: guard-kind-context
	kubectl --context $(OBS_CONTEXT) -n observability delete job k6-slo --ignore-not-found
	kubectl --context $(OBS_CONTEXT) -n observability delete configmap k6-slo-script k6-slo-params --ignore-not-found

.PHONY: test guard-kind-context test-db-pvc test-bao-rotation watch-bao-rotation k6-config run-k6-tests clean-k6-tests run-k6-slo clean-k6-slo
