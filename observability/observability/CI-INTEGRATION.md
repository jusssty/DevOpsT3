# Включение overlay в CI

Добавить в существующий `.github/workflows/ci.yml` отдельный job (не заменять существующие quality/tests/security/image jobs):

```yaml
  observability-config:
    name: Validate observability configuration
    runs-on: ubuntu-24.04
    steps:
      - uses: actions/checkout@v4
        with:
          persist-credentials: false
      - uses: actions/setup-python@v5
        with:
          python-version: "3.12"
      - name: Validate overlay
        run: bash observability/validate.sh
      - name: Validate Compose merge
        run: docker compose -f compose.yaml -f compose.observability.yaml config --quiet
```

После проверки job добавить `observability-config` в `needs` существующей job `publish`, чтобы конфигурация мониторинга проверялась до публикации образа. Важно: workflow не менялся автоматически, так как приложен текстовый экспорт, а не git checkout. После переноса файлов в настоящий репозиторий интегрируйте этот фрагмент отдельным PR и защитите main обязательным status check.
