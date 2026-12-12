// Deploy job: it runs the digest the publish workflow signed, on master.
//
// The merge gates live in .github/workflows/ci.yml — formatting, the full test
// suite, coverage, the secret scan, Trivy, the SBOM and the build provenance all
// run there, on a machine that is not also running production. The image is
// built and signed by .github/workflows/publish.yml; this job pulls that digest,
// checks the signature against the workflow's own identity, and never builds on
// the host that runs production.
//
// The release is the same implementation the laptop and the staging stack run
// (deploy/lib/release.sh): replace the colour that is not serving, switch the
// edge to it, watch a window that can send traffic back, and leave the previous
// colour running so a rollback is a switch rather than a deploy. What is
// different here is where the bytes come from — a verified digest — and that
// the scripts refuse to report success unless the container is running exactly
// that digest.
//
// Credentials: the SOPS age identity is a Jenkins file credential. Nothing is
// written to a plaintext .env — Compose reads the rendered 0440 files, and the
// deployment facts (origins, OAuth client id) live in deploy/prod/prod.env on
// the host, not in this job.
pipeline {
    agent any

    tools {
        jdk 'Java25'
    }

    parameters {
        // A tag can be moved between verification and start; a digest cannot,
        // which is why the job refuses anything else.
        string(name: 'IMAGE_REF',
               defaultValue: '',
               description: 'ghcr.io/ahogek/ctt-server@sha256:<digest> printed by the Publish workflow')
        // Long enough for a scrape, a token refresh and one pool cycle. Raise it
        // when the window needs to cover something slower, not to make a failure
        // disappear.
        string(name: 'OBSERVE_SECONDS',
               defaultValue: '300',
               description: 'How long traffic is watched on the new colour before the release is called')
        // The deploy controller may run in a bridge container. One host
        // address drives the data-plane preflight, Prometheus, the edge and
        // the application endpoints; the app containers still use loopback
        // for PostgreSQL and Redis because they are host-networked.
        string(name: 'DEPLOY_HOST',
               defaultValue: '127.0.0.1',
               description: 'Host address the agent uses for PostgreSQL, Redis, Prometheus, the edge and readiness probes')

        // Normal releases use master. An approved hotfix can point the same
        // job at develop without first merging master; master remains the
        // default so a silent branch change cannot ship unreviewed code.
        string(name: 'RELEASE_REF',
               defaultValue: 'master',
               description: 'Git ref the deploy job checks out; master for normal releases')
    }

    environment {
        REPO_DIR = '/repository/ctt-server'
        CTX_PATH = '/ctt-server'
        // One helper per build: Data plane starts it, Deploy and Report reuse
        // it, and post always removes it even when the build is aborted.
        HOST_HELPER = "ctt-release-${env.BUILD_NUMBER}"
    }

    stages {

        stage('Checkout') {
            steps {
                dir("${REPO_DIR}") {
                    git url: 'https://github.com/AhogeK/ctt-server.git',
                        branch: "${params.RELEASE_REF}"
                }
            }
        }

        stage('Tooling') {
            steps {
                dir("${REPO_DIR}") {
                    // Checked first so a missing tool names itself instead of
                    // surfacing as sops or cosign noise inside the run. The
                    // deployment host installs them with the repository script,
                    // so the failure says where they come from.
                    sh '''#!/bin/sh
                        for tool in sops cosign curl; do
                            command -v "$tool" >/dev/null || {
                                echo "$tool is not on PATH; run scripts/install.sh --tool $tool" >&2
                                exit 1
                            }
                        done
                        sops --version && python3 --version && docker compose version && cosign version \
                            || { echo "a required build tool is not usable; see docs/ops-runbook.md" >&2; exit 1; }
                    '''
                }
            }
        }

        stage('Data plane') {
            steps {
                dir("${REPO_DIR}") {
                    // The agent can be a bridge container: its 127.0.0.1 is
                    // not the deployment host's. One named, host-networked
                    // helper is created here and reused by Deploy and Report.
                    sh '''
                        set -eu
                        docker inspect jenkins-blueocean >/dev/null || {
                            echo "the jenkins-blueocean container is not visible to the agent" >&2
                            exit 1
                        }
                        socket_gid="$(stat -c %g /var/run/docker.sock)"

                        # A retry of the same build must not leave two helpers;
                        # post always is the owner of cleanup during a run.
                        docker rm -f "$HOST_HELPER" >/dev/null 2>&1 || true
                        docker run -d --name "$HOST_HELPER" --network host \
                            --user 1000:1000 --group-add "$socket_gid" \
                            --volumes-from jenkins-blueocean \
                            -v /var/run/docker.sock:/var/run/docker.sock \
                            -e HOME=/var/jenkins_home \
                            -e DOCKER_CONFIG=/var/jenkins_home/.docker \
                            -e REPO_DIR=/repository/ctt-server \
                            -e DEPLOY_HOST=127.0.0.1 \
                            -e CTT_PROMETHEUS_URL=http://127.0.0.1:9090 \
                            -e CTT_EDGE_URL=http://127.0.0.1:18080 \
                            -e CTT_EDGE_ADMIN_URL=http://127.0.0.1:2019 \
                            -e CTT_APP_HOST=127.0.0.1 \
                            -e OBSERVE_SECONDS="${OBSERVE_SECONDS:-300}" \
                            -e SECRET_GID=1000 \
                            --entrypoint bash myjenkins-blueocean:latest \
                            -c 'while :; do sleep 60; done'

                        # The quoted heredoc is read by bash inside the helper:
                        # withEnv does not cross docker run, and a sh -c wrapper
                        # would expand these variables on the agent instead.
                        docker exec -i "$HOST_HELPER" bash -s <<'HOST_HELPER_SCRIPT'
set -euo pipefail
cd "$REPO_DIR"

for tool in bash timeout curl docker; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "$tool is missing in the host-network helper" >&2
        exit 1
    }
done

# --volumes-from jenkins-blueocean is what makes these the host's files; a
# plain -v /repository would resolve on the daemon's filesystem instead.
for path in deploy/prod/prod.env deploy/edge/Caddyfile \
            deploy/prod/stack.env; do
    [ -f "$path" ] || { echo "the helper cannot see $path" >&2; exit 1; }
done

# The site key is a deployment fact, not a rendered secret: it is readable
# before the Secrets stage runs, and a missing value fails here instead of at
# container start. Only the outcome is printed, never the value.
if ! grep -Eq '^HCAPTCHA_SITE_KEY=.+' deploy/prod/prod.env; then
    echo "deploy/prod/prod.env has no non-empty HCAPTCHA_SITE_KEY" >&2
    exit 1
fi

# HCAPTCHA_SECRET_KEY is not listed here: render.sh runs in the Secrets stage,
# so a fresh host has no deploy/secrets/run/HCAPTCHA_SECRET_KEY yet. Secrets
# checks it after rendering and Deploy checks what the helper can see.
for name in DB_PASSWORD REDIS_PASSWORD JWT_SECRET_KEY \
            OAUTH_TOKEN_ENCRYPTION_KEY TOTP_ENCRYPTION_KEY \
            GITHUB_CLIENT_SECRET RESEND_API_KEY; do
    [ -s "deploy/secrets/run/$name" ] || {
        echo "the helper cannot see the rendered secret $name" >&2
        exit 1
    }
done

docker info >/dev/null || {
    echo "the helper cannot reach the Docker socket" >&2
    exit 1
}

probe_tcp() {
    timeout 3 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null
}

echo "checking the deployment host at $DEPLOY_HOST"
for port in 5432 6379 9090; do
    if ! probe_tcp "$DEPLOY_HOST" "$port"; then
        echo "$DEPLOY_HOST:$port is not accepting connections on the deployment host" >&2
        exit 1
    fi
done
curl -sf --max-time 5 "$CTT_PROMETHEUS_URL/-/ready" >/dev/null || {
    echo "Prometheus is not answering at $CTT_PROMETHEUS_URL; the observation window needs the probes" >&2
    exit 1
}
echo "the host's PostgreSQL, Redis and Prometheus answer from the host-network helper"
HOST_HELPER_SCRIPT
                    '''
                }
            }
        }

        stage('Secrets') {
            steps {
                dir("${REPO_DIR}") {
                    withCredentials([file(credentialsId: 'ctt-sops-age-identity', variable: 'SOPS_AGE_KEY_FILE')]) {
                        sh '''
                            set -euo pipefail
                            export SECRET_GID="${SECRET_GID:-$(id -g)}"
                            # One rendered payload per host: the observability
                            # stack on this machine reads the same directory
                            # (deploy/observability/docker-compose.yaml), and a
                            # second copy is how the two drift apart.
                            ./deploy/secrets/render.sh --env prod

                            # The guard rejects a production start without these,
                            # and finding out from the container's exit code
                            # after a switch is too late.
                            for name in DB_PASSWORD REDIS_PASSWORD JWT_SECRET_KEY \
                                        OAUTH_TOKEN_ENCRYPTION_KEY TOTP_ENCRYPTION_KEY \
                                        GITHUB_CLIENT_SECRET HCAPTCHA_SECRET_KEY RESEND_API_KEY; do
                                if [ ! -s "deploy/secrets/run/$name" ]; then
                                    echo "missing rendered secret: $name" >&2
                                    exit 1
                                fi
                            done
                        '''
                    }
                }
            }
        }

        // A package that only the owner can pull needs a registry credential.
        // When the credential is absent the stage says so and continues: a
        // public package needs no login, and failing here would hide that
        // choice behind a missing secret.
        stage('Registry login') {
            steps {
                script {
                    try {
                        withCredentials([usernamePassword(credentialsId: 'ctt-ghcr-registry',
                                                          usernameVariable: 'GHCR_USERNAME',
                                                          passwordVariable: 'GHCR_TOKEN')]) {
                            sh '''
                                echo "$GHCR_TOKEN" | docker login ghcr.io \
                                    --username "$GHCR_USERNAME" --password-stdin
                            '''
                        }
                    } catch (Exception e) {
                        def message = e.message ?: ''
                        if (!message.contains('ctt-ghcr-registry')) {
                            throw e
                        }
                        echo 'No ctt-ghcr-registry credential: the package must be publicly pullable.'
                    }
                }
            }
        }

        stage('Verify image') {
            steps {
                dir("${REPO_DIR}") {
                    sh '''
                        set -euo pipefail
                        if [ -z "${IMAGE_REF:-}" ]; then
                            echo "IMAGE_REF is empty: pass the digest printed by the Publish workflow" >&2
                            exit 1
                        fi
                        case "$IMAGE_REF" in
                            *@sha256:*) ;;
                            *) echo "IMAGE_REF must pin a digest, not a tag: $IMAGE_REF" >&2; exit 1 ;;
                        esac
                        # A registry path is lowercase by definition, and
                        # verify-image can only sign off the form the registry
                        # resolves. Recording that same string is what makes the
                        # deploy stage run the reference that was checked.
                        IMAGE_REF="$(printf '%s' "$IMAGE_REF" | tr '[:upper:]' '[:lower:]')"
                        deploy/verify-image.sh "$IMAGE_REF"
                        mkdir -p build/jenkins
                        printf '%s\n' "$IMAGE_REF" > build/jenkins/image-ref
                    '''
                }
            }
        }

        stage('Deploy') {
            steps {
                dir("${REPO_DIR}") {
                    // No withEnv here: the helper already carries the explicit
                    // loopback endpoints set when Data plane created it.
                    sh '''
                        set -eu
                        docker exec -i "$HOST_HELPER" bash -s <<'HOST_HELPER_SCRIPT'
set -euo pipefail
cd "$REPO_DIR"

for tool in bash timeout curl docker; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "$tool is missing in the host-network helper" >&2
        exit 1
    }
done

for path in build/jenkins/image-ref deploy/prod/prod.env \
            deploy/edge/Caddyfile deploy/prod/stack.env; do
    [ -f "$path" ] || { echo "the helper cannot see $path" >&2; exit 1; }
done
for name in DB_PASSWORD REDIS_PASSWORD JWT_SECRET_KEY \
            OAUTH_TOKEN_ENCRYPTION_KEY TOTP_ENCRYPTION_KEY \
            GITHUB_CLIENT_SECRET HCAPTCHA_SECRET_KEY RESEND_API_KEY; do
    [ -s "deploy/secrets/run/$name" ] || {
        echo "the helper cannot see the rendered secret $name" >&2
        exit 1
    }
done

echo "observation targets: prometheus=${CTT_PROMETHEUS_URL} edge=${CTT_EDGE_URL} admin=${CTT_EDGE_ADMIN_URL} app=${CTT_APP_HOST}"

# The edge only; colours start through the release, so a
# container never comes up from an unverified image.
./deploy/prod/up.sh

[ -L deploy/prod/edge-upstream/active.caddy ] || {
    echo "the helper cannot see the edge upstream symlink" >&2
    exit 1
}

probe_tcp() {
    timeout 3 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null
}
for port in 18080 2019; do
    if ! probe_tcp "$DEPLOY_HOST" "$port"; then
        echo "$DEPLOY_HOST:$port is not answering after the edge started" >&2
        exit 1
    fi
done
curl -sf --max-time 5 "$CTT_EDGE_ADMIN_URL/config/" >/dev/null || {
    echo "the edge admin is not answering on $CTT_EDGE_ADMIN_URL" >&2
    exit 1
}

IMAGE_REF="$(cat build/jenkins/image-ref)"
export IMAGE_REF

serving="$(./deploy/prod/switch-colour.sh)" || { echo "cannot read which colour serves now; is the edge up?" >&2; exit 1; }
serving="${serving%% *}"

set -- --next --image "$IMAGE_REF" --observe "${OBSERVE_SECONDS}"
case "$serving" in
    unknown) set -- --first-release "$@"
             echo "nothing is serving yet: this is the first release" ;;
    blue|green) ;;
    *) echo "cannot read which colour serves now: $serving" >&2; exit 1 ;;
esac
./deploy/prod/release.sh "$@"
HOST_HELPER_SCRIPT
                    '''
                }
            }
        }


        stage('Report') {
            steps {
                dir("${REPO_DIR}") {
                    sh '''
                        set -eu
                        # Reading the live edge is host-dependent: it runs in
                        # the same helper with the same loopback endpoints.
                        docker exec -i "$HOST_HELPER" bash -s <<'HOST_HELPER_SCRIPT'
set -euo pipefail
cd "$REPO_DIR"
[ -L deploy/prod/edge-upstream/active.caddy ] || {
    echo "the helper cannot see the edge upstream symlink" >&2
    exit 1
}
running="$(./deploy/prod/switch-colour.sh)" || { echo "cannot read the live edge after release" >&2; exit 1; }
echo "serving: $running"

HOST_HELPER_SCRIPT

                        # Read-only container facts stay on the agent through
                        # the Docker socket; they do not depend on loopback.
                        for colour in blue green; do
                            id="$(docker ps -q -f "name=ctt-prod-app-$colour" || true)"
                            if [ -n "$id" ]; then
                                echo "$colour: $(docker inspect --format '{{.Config.Image}}' "$id")"
                            fi
                        done
                        echo "roll back with: ./deploy/prod/release.sh --rollback"
                    '''
                }
            }
        }
    }

    post {
        always {
            sh '''#!/bin/sh
                # release.sh has finished (or the build was aborted): only now
                # remove the per-build helper. --rm would not cover an abort.
                docker rm -f "$HOST_HELPER" >/dev/null 2>&1 || true
            '''
        }
        success {
            echo "Release passed its window. Rollback stays one command away; the previous colour is still running."
        }
        failure {
            sh '''#!/bin/sh
                for colour in blue green; do
                    docker logs "ctt-prod-app-$colour" --tail 60 2>&1 | sed "s/^/[$colour] /" || true
                done
            '''
            echo "Release failed — check Console Output above; traffic was returned to the previous colour when the window saw a breach"
        }
    }
}
