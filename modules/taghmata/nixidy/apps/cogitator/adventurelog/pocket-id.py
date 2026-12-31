# Runs at every start, before the app listens: the Pocket ID login, which
# upstream only documents as a form in the admin panel.
import os

from allauth.socialaccount.models import SocialApp
from django.conf import settings
from django.contrib.sites.models import Site

client_id = os.environ["OIDC_CLIENT_ID"]
app, _ = SocialApp.objects.update_or_create(
    provider="openid_connect",
    name="Pocket ID",
    defaults={
        "provider_id": client_id,
        "client_id": client_id,
        "secret": os.environ["OIDC_CLIENT_SECRET"],
        "settings": {"server_url": os.environ["OIDC_SERVER_URL"]},
    },
)
app.sites.set([Site.objects.get(id=settings.SITE_ID)])
print("Pocket ID login configured.")
