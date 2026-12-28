# Kindle Drop

Минималистичная отправка книг с iPhone напрямую на Kindle Paperwhite (KOReader) **без компьютера и без серверов**.

## Как это работает
1. На iPhone открываешь веб-страницу **Kindle Drop** (добавляется на экран «Домой» как иконка-приложение) и выбираешь `.epub` (или `.fb2` / `.mobi` / `.pdf`).
2. Книга улетает в твой приватный GitHub-репозиторий `kindle-inbox` (папка `inbox/`).
3. На Kindle установлен лёгкий плагин `kindledrop.koplugin` (исходники в `koreader-plugin/kindledrop.koplugin/`): как только включаешь Wi-Fi (или нажимаешь «Kindle Drop: проверить книги»), он сам скачивает все книги из очереди в `/mnt/us/documents/Books/`, удаляет их из очереди и обновляет полку.

## Безопасность
- Веб-страница не содержит никаких ключей — токен хранится локально в `localStorage` iPhone.
- Используй GitHub Fine-grained Personal Access Token с доступом **только** к репозиторию `kindle-inbox` (`Contents: Read and write`).
