# Router Control Bootstrap

Установка Router Control на чистый Ubuntu 24.04 с любого места — в консоли сервера:

```bash
curl -fsSL https://raw.githubusercontent.com/router-control/bootstrap/main/install.sh | bash
```

Локальные файлы и рабочий компьютер не нужны. Установщик поддерживает GitHub Deploy Key с read-only доступом. Если ключ не настроен, скрыто запросит fine-grained token с `Contents: Read` только для приватного репозитория приложения.

Скрипт устанавливает Node.js LTS с проверкой SHA-256, PostgreSQL, NGINX, приложение и systemd. В конце выводит адрес панели, логин и пароль администратора либо ошибку. Журнал: `/var/log/router-control-bootstrap.log`.
