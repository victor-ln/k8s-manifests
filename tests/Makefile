NAMESPACE ?= prod-apps
PROD_CLUSTER ?= poc-prod
PROD_CONTEXT ?= kind-$(PROD_CLUSTER)

# =============================================================================
# Execução dos testes do laboratório. Pode ser chamado direto (make -C tests …)
# ou pelos alvos encaminhados do Makefile raiz. Os caminhos são relativos a
# tests/ — os scripts resolvem suas próprias dependências (lib.sh) via $0.
# =============================================================================

# Suíte determinística: persistência do PVC + revogação de credencial do OpenBao
test: test-db-pvc test-bao-rotation

guard-kind-context:
	@case "$(PROD_CONTEXT)" in \
	  kind-?*) ;; \
	  *) echo "ERRO: contexto '$(PROD_CONTEXT)' não é de um cluster kind (kind-*); nada foi executado." >&2; exit 1 ;; \
	esac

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

.PHONY: test guard-kind-context test-db-pvc test-bao-rotation watch-bao-rotation k6-config run-k6-tests clean-k6-tests
