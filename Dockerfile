FROM alpine/azure_cli:1.5.6

RUN apk add --no-cache jq util-linux bc

WORKDIR /app

COPY ./acr-cleanup.sh .
# Verifica se o arquivo .env existe antes de copiá-lo
RUN if [ -f .env ]; then \
    cp .env /app/.env; \
    fi

CMD ["bash", "./acr-cleanup.sh"]
