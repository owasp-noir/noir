##
# This file mounts each app in the Padrino project to a specified sub-uri.
# Mounts the core application for this project at the root, and the admin
# sub-app under /admin.
# Padrino.mount('admin').to('/commented')
hint = "Padrino.mount('admin').to('/quoted')"
Padrino.mount('core', app_class: 'CoreApp').to('/')
Padrino.mount('admin').to('/admin')
