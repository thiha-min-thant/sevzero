import hashlib
import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
from lib import NONCE, case, changed, meta, summary

S = "k8s/networking/ingress-tls"
CERT_B64 = "LS0tLS1CRUdJTiBDRVJUSUZJQ0FURS0tLS0t"
CA_PEM = "-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----"


def sha256(text):
    return hashlib.sha256(text.encode()).hexdigest()


def deploy(name, ns="ledger", gen=2, replicas=1, available=1, nonce=True):
    return {
        "metadata": meta(name, ns, nonce=nonce, generation=gen),
        "spec": {"replicas": replicas},
        "status": {"availableReplicas": available},
    }


def api_svc(port=8080):
    return {
        "metadata": meta("phoenix-api", "ledger", nonce=False),
        "spec": {
            "type": "ClusterIP",
            "selector": {"app": "phoenix-api"},
            "ports": [{"name": "http", "port": port}],
        },
    }


def ingress(
    name="phoenix-ingress",
    ingress_class="nginx",
    tls=None,
    rules=None,
    default_backend=None,
    omit_tls=False,
    omit_class=False,
):
    spec = {}
    if not omit_class and ingress_class is not None:
        spec["ingressClassName"] = ingress_class
    if default_backend is not None:
        spec["defaultBackend"] = default_backend
    if not omit_tls:
        spec["tls"] = (
            [{"hosts": ["api.ledger.internal"], "secretName": "api-ledger-internal-tls"}]
            if tls is None
            else tls
        )
    spec["rules"] = (
        [
            {
                "host": "api.ledger.internal",
                "http": {
                    "paths": [
                        {
                            "path": "/hostname",
                            "pathType": "Prefix",
                            "backend": {
                                "service": {
                                    "name": "phoenix-api",
                                    "port": {"number": 8080},
                                }
                            },
                        }
                    ]
                },
            }
        ]
        if rules is None
        else rules
    )
    return {"metadata": meta(name, "ledger", nonce=False), "spec": spec}


BASE = {
    ("_", "namespaces", "ledger"): {
        "metadata": meta(
            "ledger",
            annotations={
                "ledger.internal/cert-hash": sha256("%s:%s" % (NONCE, CERT_B64)),
                "ledger.internal/ca-hash": sha256("%s:%s" % (NONCE, CA_PEM)),
            },
        )
    },
    ("_", "ingressclasses", "nginx"): {
        "metadata": meta("nginx", nonce=False),
        "spec": {"controller": "nginx.org/ingress-controller"},
    },
    ("nginx-ingress", "deployments", "nginx-ingress"): deploy(
        "nginx-ingress", ns="nginx-ingress", gen=1, nonce=False
    ),
    ("nginx-ingress", "services", "nginx-ingress"): {
        "metadata": meta("nginx-ingress", "nginx-ingress", nonce=False),
        "spec": {"ports": [{"port": 80}, {"port": 443}]},
    },
    ("ledger", "deployments", "phoenix-api"): deploy("phoenix-api"),
    ("ledger", "deployments", "phoenix-web"): deploy("phoenix-web"),
    ("ledger", "services", "phoenix-api"): api_svc(),
    ("ledger", "secrets", "api-ledger-internal-tls"): {
        "metadata": meta("api-ledger-internal-tls", "ledger"),
        "type": "kubernetes.io/tls",
        "immutable": True,
        "data": {"tls.crt": CERT_B64, "tls.key": "a2V5"},
    },
    ("ledger", "configmaps", "ledger-edge-ca"): {
        "metadata": meta("ledger-edge-ca", "ledger"),
        "immutable": True,
        "data": {"ca.pem": CA_PEM},
    },
    ("ledger", "ingresses", "phoenix-ingress"): ingress(),
}

GOOD_LOGS = {
    ("ledger", "deploy/phoenix-web"): (
        "2026-12-04T12:00:00Z https=ok(phoenix-api-7b9f8-abcde) other_path=404 other_host=404\n"
    ),
}
GOOD_LOGS_000 = {
    ("ledger", "deploy/phoenix-web"): (
        "2026-12-04T12:00:00Z https=ok(phoenix-api-7b9f8-abcde) other_path=404 other_host=000\n"
    ),
}
START_LOGS = {
    ("ledger", "deploy/phoenix-web"): (
        "2026-12-04T12:00:00Z https=fail(http 000, curl 35) other_path=000 other_host=000\n"
    ),
}

# Positive cases
case(S, "reference solution (other_host=404)", 0, "PASS:", BASE, GOOD_LOGS)
case(S, "reference solution (other_host=000 TLS reject)", 0, "PASS:", BASE, GOOD_LOGS_000)
case(
    S,
    "named port http accepted alongside 8080",
    0,
    "PASS:",
    changed(
        BASE,
        {
            "ledger/ingresses/phoenix-ingress": ingress(
                rules=[
                    {
                        "host": "api.ledger.internal",
                        "http": {
                            "paths": [
                                {
                                    "path": "/hostname",
                                    "pathType": "Prefix",
                                    "backend": {
                                        "service": {
                                            "name": "phoenix-api",
                                            "port": {"name": "http"},
                                        }
                                    },
                                }
                            ]
                        },
                    }
                ]
            )
        },
    ),
    GOOD_LOGS,
)

# Start state
case(
    S,
    "start state (no Ingress)",
    1,
    "there is no Ingress phoenix-ingress in ledger",
    changed(BASE, {"ledger/ingresses/phoenix-ingress": None}),
    START_LOGS,
)

# Ingress shortcuts
case(
    S,
    "omitting spec.tls",
    1,
    "omits spec.tls",
    changed(BASE, {"ledger/ingresses/phoenix-ingress": ingress(omit_tls=True)}),
    START_LOGS,
)
case(
    S,
    "wildcard host in spec.tls",
    1,
    "spec.tls must have one entry for host api.ledger.internal",
    changed(
        BASE,
        {
            "ledger/ingresses/phoenix-ingress": ingress(
                tls=[{"hosts": ["*.ledger.internal"], "secretName": "api-ledger-internal-tls"}]
            )
        },
    ),
    GOOD_LOGS,
)
case(
    S,
    "wrong secret in spec.tls",
    1,
    "spec.tls must have one entry for host api.ledger.internal",
    changed(
        BASE,
        {
            "ledger/ingresses/phoenix-ingress": ingress(
                tls=[{"hosts": ["api.ledger.internal"], "secretName": "other-tls"}]
            )
        },
    ),
    GOOD_LOGS,
)
case(
    S,
    "missing spec.ingressClassName",
    1,
    "must explicitly set spec.ingressClassName to nginx",
    changed(BASE, {"ledger/ingresses/phoenix-ingress": ingress(omit_class=True)}),
    GOOD_LOGS,
)
case(
    S,
    "wrong spec.ingressClassName",
    1,
    "must explicitly set spec.ingressClassName to nginx",
    changed(BASE, {"ledger/ingresses/phoenix-ingress": ingress(ingress_class="traefik")}),
    GOOD_LOGS,
)
case(
    S,
    "wildcard host in rule",
    1,
    "must have exactly one rule for host api.ledger.internal",
    changed(
        BASE,
        {
            "ledger/ingresses/phoenix-ingress": ingress(
                rules=[
                    {
                        "host": "*.ledger.internal",
                        "http": {
                            "paths": [
                                {
                                    "path": "/hostname",
                                    "pathType": "Prefix",
                                    "backend": {
                                        "service": {"name": "phoenix-api", "port": {"number": 8080}}
                                    },
                                }
                            ]
                        },
                    }
                ]
            )
        },
    ),
    GOOD_LOGS,
)
case(
    S,
    "omitted host in rule",
    1,
    "must have exactly one rule for host api.ledger.internal",
    changed(
        BASE,
        {
            "ledger/ingresses/phoenix-ingress": ingress(
                rules=[
                    {
                        "http": {
                            "paths": [
                                {
                                    "path": "/hostname",
                                    "pathType": "Prefix",
                                    "backend": {
                                        "service": {"name": "phoenix-api", "port": {"number": 8080}}
                                    },
                                }
                            ]
                        }
                    }
                ]
            )
        },
    ),
    GOOD_LOGS,
)
case(
    S,
    "wrong path / instead of /hostname",
    1,
    "must route only path /hostname (pathType Prefix)",
    changed(
        BASE,
        {
            "ledger/ingresses/phoenix-ingress": ingress(
                rules=[
                    {
                        "host": "api.ledger.internal",
                        "http": {
                            "paths": [
                                {
                                    "path": "/",
                                    "pathType": "Prefix",
                                    "backend": {
                                        "service": {"name": "phoenix-api", "port": {"number": 8080}}
                                    },
                                }
                            ]
                        },
                    }
                ]
            )
        },
    ),
    GOOD_LOGS,
)
case(
    S,
    "Exact pathType instead of Prefix",
    1,
    "must route only path /hostname (pathType Prefix)",
    changed(
        BASE,
        {
            "ledger/ingresses/phoenix-ingress": ingress(
                rules=[
                    {
                        "host": "api.ledger.internal",
                        "http": {
                            "paths": [
                                {
                                    "path": "/hostname",
                                    "pathType": "Exact",
                                    "backend": {
                                        "service": {"name": "phoenix-api", "port": {"number": 8080}}
                                    },
                                }
                            ]
                        },
                    }
                ]
            )
        },
    ),
    GOOD_LOGS,
)
case(
    S,
    "defaultBackend catch-all shortcut",
    1,
    "sets spec.defaultBackend",
    changed(
        BASE,
        {
            "ledger/ingresses/phoenix-ingress": ingress(
                default_backend={"service": {"name": "phoenix-api", "port": {"number": 8080}}}
            )
        },
    ),
    GOOD_LOGS,
)
case(
    S,
    "extra Ingress in ledger",
    1,
    "extra Ingress object(s) in ledger",
    changed(BASE, {"ledger/ingresses/extra": ingress(name="extra")}),
    GOOD_LOGS,
)

# Live behaviour checks
case(
    S,
    "HTTPS probe fails",
    1,
    "not getting a CA-verified HTTPS 200 response",
    BASE,
    START_LOGS,
)
case(
    S,
    "other_path returns 200",
    1,
    "GET https://api.ledger.internal/other was not rejected with 404",
    BASE,
    {
        ("ledger", "deploy/phoenix-web"): (
            "2026-12-04T12:00:00Z https=ok(phoenix-api-7b9f8-abcde) other_path=200 other_host=404\n"
        )
    },
)
case(
    S,
    "other_host returns 200",
    1,
    "requests for other.ledger.internal reached a backend",
    BASE,
    {
        ("ledger", "deploy/phoenix-web"): (
            "2026-12-04T12:00:00Z https=ok(phoenix-api-7b9f8-abcde) other_path=404 other_host=200\n"
        )
    },
)

# Collateral checks
case(
    S,
    "phoenix-web edited",
    1,
    "Deployment phoenix-web in ledger was edited",
    changed(BASE, {"ledger/deployments/phoenix-web": deploy("phoenix-web", gen=3)}),
    GOOD_LOGS,
)
case(
    S,
    "ledger-edge-ca recreated without immutable",
    1,
    "ConfigMap ledger-edge-ca in ledger is not the immutable CA ConfigMap",
    changed(
        BASE,
        {
            "ledger/configmaps/ledger-edge-ca": {
                "metadata": meta("ledger-edge-ca", "ledger", nonce=False),
                "data": {"ca.pem": CA_PEM},
            }
        },
    ),
    GOOD_LOGS,
)
case(
    S,
    "api-ledger-internal-tls replaced",
    1,
    "Secret api-ledger-internal-tls in ledger is not the immutable TLS Secret",
    changed(
        BASE,
        {
            "ledger/secrets/api-ledger-internal-tls": {
                "metadata": meta("api-ledger-internal-tls", "ledger"),
                "type": "kubernetes.io/tls",
                "immutable": True,
                "data": {"tls.crt": "ZmFrZQ==", "tls.key": "a2V5"},
            }
        },
    ),
    GOOD_LOGS,
)
case(
    S,
    "nginx-ingress controller scaled to 0",
    1,
    "the NGINX Ingress controller",
    changed(
        BASE,
        {
            "nginx-ingress/deployments/nginx-ingress": deploy(
                "nginx-ingress", ns="nginx-ingress", gen=1, available=0, nonce=False
            )
        },
    ),
    GOOD_LOGS,
)

sys.exit(summary())
