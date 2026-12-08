FROM composer:2.8.8
WORKDIR /app
COPY composer.json .
RUN composer install --no-dev --no-interaction --no-plugins --no-scripts
COPY src ./src
COPY dump.php .
ENTRYPOINT ["php", "dump.php"]
