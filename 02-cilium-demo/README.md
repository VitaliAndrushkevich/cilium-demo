**English** | [Русский](./README.ru.md)

# Lab 02 · Cilium on Amazon EKS with enablement of Gateway API

In this lab you build an EKS cluster with two Spot workers. Cilium handles pod networking and replaces kube-proxy, and you expose services through the Cilium Gateway API. The AWS Load Balancer Controller creates the AWS load balancer that sends traffic to the gateway. The EKS CoreDNS add-on provides service discovery.

## Environment

| Software | Version |
|----------|---------|
| EKS      | 1.37    |
| Cilium   | 1.20+   |

## Prerequisites

- Terraform 1.10 or later, the AWS CLI, Helm 3.10 or later, and kubectl.
- AWS credentials. Use the same IAM identity for Terraform and kubectl, because EKS gives that identity cluster admin access when it creates the cluster.
- An AWS region with at least two Availability Zones. The Terraform code does not hard-code a region. It uses the region from your AWS configuration, so set it once in your shell and every command below picks it up:

  ```sh
  export AWS_REGION="eu-north-1"   # use any region you like, in my case that's eu-north-1
  ```

- An S3 backend, set up with the [repository instructions](../README.md). The backend reads the region from `AWS_REGION` too, so the bucket must live in that region. Use `cilium-demo-02/terraform.tfstate` as the state key for this lab.

### 0. Why actually Cilium?

Cilium is a CNCF graduated CNI for Kubernetes. It uses eBPF in the Linux kernel, so networking, security and observability run fast without iptables or sidecar proxies. You can choose between overlay and native routing, and you can replace kube-proxy to handle large clusters better.

It also includes Ingress and Gateway API support, strong identity-based network policies (L3 to L7, including DNS), and optional pod-to-pod encryption. For visibility, Hubble shows traffic flows and policy decisions without any changes to your apps.

<details>
<summary>New to AWS? How pods get AWS permissions (click to open)</summary>

A pod sometimes needs to call AWS APIs. Here, `cilium-operator` creates network interfaces and the AWS Load Balancer Controller creates load balancers. By default a pod has no AWS permissions, so we give them through an IAM role. There are three common ways:

1. **Node role.** Attach the policy to the IAM role of the worker node. It is simple, but every pod on the node gets the permissions, even pods that don't need them. Fine for a quick demo, not for production.
2. **IRSA (IAM roles for service accounts).** Each workload gets its own role. The role trusts one Kubernetes service account, and we annotate that service account with the role ARN (`eks.amazonaws.com/role-arn`). IAM needs an OIDC provider for the cluster, so it can trust the cluster's tokens.
3. **EKS Pod Identity.** The same idea, but we link the role to the service account with an EKS API call. It needs the `eks-pod-identity-agent` add-on, but no OIDC provider and no annotation.

Security points:

- **Node role.** Any pod that can reach the instance metadata service (IMDS) can read the node credentials. If one app is compromised, the attacker gets the permissions of the whole node. Setting the IMDS hop limit to `1` blocks pods from IMDS, but this lab uses `2` (see step 3). That is why the node role here has no ENI permissions.
- **IRSA.** Credentials are short-lived and issued per pod. The role's trust policy must pin the exact namespace and service account (the `sub` condition). If you skip it, any service account in the cluster can assume the role. Anyone who can create pods with that service account gets the role too, so protect it with RBAC.
- **EKS Pod Identity.** The trust policy only names `pods.eks.amazonaws.com`, so there is no cluster-specific OIDC setup to get wrong. The link between role and service account is managed in the EKS API, so IAM admins and cluster admins can be different teams. The same role can be reused across clusters.
- **All three.** Containers are not a security boundary. Pods that share a node share a kernel, so keep the policies narrow.

With 2 and 3, only pods that use that service account get the permissions. This follows least privilege.

This lab uses IRSA for both the Cilium operator and the AWS Load Balancer Controller. Terraform creates the OIDC provider and the roles, and later steps annotate the service accounts.

Docs: [IAM roles for service accounts](https://docs.aws.amazon.com/eks/latest/userguide/iam-roles-for-service-accounts.html), [EKS Pod Identity](https://docs.aws.amazon.com/eks/latest/userguide/pod-identities.html)

</details>

## 1. Set up and preparation

We start with the control plane only, and add workers after Cilium is installed. This is a chicken-and-egg problem. Without a CNI, nodes never become `Ready`, so Terraform waits for the node group a long time and then fails. Splitting the apply in two avoids that wait.

### Create the control plane

In [locals.tf](./terraform/locals.tf), turn off the worker and the NLB permissions for now:

```txt
is_eks_initialized         = false
enable_nlb_iam_permissions = false
```

Then run, from `02-cilium-demo/terraform`. If you're in the root repo folder, then:

```sh
cd 02-cilium-demo/terraform
```

```sh
terraform init
terraform apply
```

What Terraform creates in this first apply:

- A VPC with one public subnet and two private subnets in different AZs, plus a NAT gateway.
- The EKS cluster `cilium-demo-02`, with IAM roles for the control plane and for the nodes.
- An IAM OIDC provider and a dedicated IAM role for `cilium-operator` (see "IAM roles" in step 3).

Key points:

- `bootstrap_self_managed_addons = false` skips the default `vpc-cni` and `kube-proxy`. Cilium replaces both.
- Access mode is `API`, and the identity that runs Terraform becomes cluster admin.
- There are no nodes yet, on purpose. Without a CNI, a node would join as `Not Ready`.

### Prepare kubectl

```sh
aws eks update-kubeconfig --region $AWS_REGION --name cilium-demo-02
kubectl cluster-info
```

## 2. Install Cilium

You can install Cilium with the Cilium CLI or with Helm. Lab 01 used the CLI. Here we use Helm, so every setting is visible and easy to change.

Cilium runs here in AWS ENI mode with native routing, and it replaces kube-proxy. Run this from `02-cilium-demo/terraform`, because the command reads Terraform outputs:

```sh
export CILIUM_VERSION="1.20.4"

helm install cilium oci://quay.io/cilium/charts/cilium \
  --version "${CILIUM_VERSION}" \
  --namespace kube-system \
  --set eni.enabled=true \
  --set ipam.mode=eni \
  --set egressMasqueradeInterfaces=eth+ \
  --set routingMode=native \
  --set kubeProxyReplacement=true \
  --set k8sServiceHost="$(terraform output -raw cluster_endpoint_for_cilium)" \
  --set k8sServicePort=443 \
  --set serviceAccounts.operator.annotations."eks\.amazonaws\.com/role-arn"="$(terraform output -raw cilium_operator_role_arn)"
```

There are no nodes yet, so the pods stay `Pending` until the worker joins in the next step. That is expected.

Helm values:

| Option | What it does |
|--------|--------------|
| `eni.enabled=true` | Turns on AWS ENI mode. Pods get VPC-native IPs from Elastic Network Interfaces. |
| `ipam.mode=eni` | Pod IPs come from the ENIs attached to the node, not from a cluster-pool CIDR. |
| `egressMasqueradeInterfaces=eth+` | NAT outgoing traffic on `eth0`, `eth1` and so on. `eth+` also covers the secondary ENIs. |
| `routingMode=native` | No VXLAN or Geneve. Traffic is routed directly through the VPC. |
| `kubeProxyReplacement=true` | Cilium handles Service load balancing with eBPF instead of kube-proxy. |
| `k8sServiceHost` | The EKS API hostname without `https://`. Without kube-proxy, Cilium needs it to reach the API server. |
| `k8sServicePort=443` | The port EKS serves the API on. |
| `serviceAccounts.operator.annotations` | Links the `cilium-operator` service account to its own IAM role (IRSA). The operator needs it to manage ENIs. |

References:
- https://github.com/cilium/cilium/releases
- https://cilium.io/blog/2025/06/19/eks-eni-install/
- https://docs.cilium.io/en/stable/installation/k8s-install-helm/

## 3. Add the worker nodes

Cilium is installed, so the nodes can now become `Ready`. In [locals.tf](./terraform/locals.tf), turn the worker on:

```txt
is_eks_initialized = true
```

Then apply terraform again from `02-cilium-demo/terraform`:

```sh
terraform apply
```

What Terraform creates:

- A managed node group with 2 Spot `t3.small` workers in the private subnets, built from a launch template.
- The EKS add-ons: `coredns`, `metrics-server` and `eks-node-monitoring-agent`.

Once the nodes join, the Cilium operator attaches ENIs to them and hands out pod IPs. The `Pending` pods then start.

> **Note:** the launch template ([eks.tf](./terraform/eks.tf)) sets the IMDS hop limit to `2` instead of the default `1`. Pods need it later. The reason is explained when we install the AWS Load Balancer Controller.

### IAM roles

Terraform creates three roles:

| Role | Policy | Purpose |
|------|--------|---------|
| Cluster | `AmazonEKSClusterPolicy` | Control plane manages AWS resources |
| Node | `AmazonEKSWorkerNodePolicy` | Node registers with the cluster |
| Node | `AmazonEC2ContainerRegistryReadOnly` | Node pulls add-on images from ECR |
| `cilium-operator` | `AmazonEKS_CNI_Policy` | Cilium manages ENIs and pod IPs |

The last role is the one to remember. In ENI mode, `cilium-operator` calls the EC2 API to create ENIs and assign private IPs, which become pod IPs.

We give it its own role through IRSA, and not through the node role. Only the `kube-system/cilium-operator` service account can assume it (see `iam.tf`). Other pods on the node get no ENI permissions. The Helm flag from step 2 links the service account to the role.

If the role is missing or not linked:

- the operator fails with `UnauthorizedOperation`
- the agent logs `Waiting for cidr pool to become available`
- the node keeps the `node.cilium.io/agent-not-ready` taint
- CoreDNS and metrics-server stay `Pending`

> **Note:** the simpler demo shortcut is to attach `AmazonEKS_CNI_Policy` to the node role. It works, but every pod on the node can then use the ENI permissions.

Docs: [Cilium ENI IPAM: required privileges](https://docs.cilium.io/en/stable/network/concepts/ipam/eni/#required-privileges) (the operator is the only component that calls the EC2 API), [IAM roles for service accounts](https://docs.aws.amazon.com/eks/latest/userguide/iam-roles-for-service-accounts.html)

### Verify

```sh
kubectl -n kube-system get pods
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status --brief
```

For details, drop `--brief`:

```sh
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status
```

Lines to look for:

```txt
Kubernetes:              Ok         1.37 (v1.37.1-eks-577a51e) [linux/amd64]
...
KubeProxyReplacement:    True
...
Cilium:                  Ok   1.20.4 (v1.20.4-beb276d2)
...
Routing:                 Network: Native   Host: BPF
...
Controller Status:       34/34 healthy
```

## 4. Enable the Cilium Gateway API

Gateway API is the successor of Ingress. Cilium implements it with its Envoy proxy, so there is nothing extra to run in the cluster. Cilium needs three things:

- kube-proxy replacement. We enabled it in step 2.
- The Gateway API CRDs, installed before the Cilium operator starts.
- A way to create `LoadBalancer` Services. We add this in the load balancer controller step.

### Install the CRDs

Cilium 1.20 supports Gateway API `v1.6.3`, so we install that version (standard channel):

```sh
kubectl apply --server-side -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.6.3/standard-install.yaml
```

### Turn it on in Cilium

```sh
export CILIUM_VERSION="1.20.4"

helm upgrade cilium oci://quay.io/cilium/charts/cilium \
  --version "${CILIUM_VERSION}" \
  --namespace kube-system \
  --reuse-values \
  --set gatewayAPI.enabled=true
```

`--reuse-values` keeps the settings from step 2, including the operator role annotation.

The operator looks for the CRDs only at start-up, so restart it and the agents:

```sh
kubectl rollout restart -n kube-system deploy/cilium-operator
kubectl rollout restart -n kube-system ds/cilium
```

### Verify

Wait until the pods are back, then check the GatewayClass:

```sh
kubectl get gatewayclasses.gateway.networking.k8s.io
```

```txt
NAME     CONTROLLER                     ACCEPTED   AGE
cilium   io.cilium/gateway-controller   True       2m34s
```

`ACCEPTED: True` means Cilium is ready to handle Gateways.

References:
- https://docs.cilium.io/en/stable/network/servicemesh/gateway-api/gateway-api/
- https://gateway-api.sigs.k8s.io/guides/getting-started/introduction/

## 5. Choose how traffic enters the cluster

Before we create a Gateway, we decide how North-South traffic (from the internet to our pods) reaches it. There are three common ways.

### Option A: public nodes, Gateway on a NodePort

The nodes sit in public subnets. Cilium (Envoy) is exposed through a `NodePort` Service, and the node security group opens that port (30000-32767 by default) to the internet. There is no load balancer to create or maintain.

### Option B: public nodes, Envoy on the host network

The nodes also sit in public subnets, but Envoy listens directly on the node ports, for example 80 and 443. This is the Gateway API host network mode, and there is no `LoadBalancer` Service. Traffic reaches the node's public IP, and Envoy routes it to the backend.

A and B fit small setups with a tight budget:

- personal labs, demos and learning clusters
- dev, test and short-lived preview environments
- single-node or edge clusters
- early MVPs where every fixed monthly cost matters

The trade-offs are the same for both:

- Nodes are exposed to the internet, so the attack surface is larger.
- The entry point is the node's public IP. If a node is replaced (Spot interruption, upgrade, scaling), the IP changes and DNS has to follow.
- There are no managed health checks and no multi-AZ entry point.
- In B, the ports must be free on the node, so only one Gateway can use a port per node.

### Option C: load balancer in front of the cluster (our choice)

A load balancer takes the traffic from the internet and forwards it to the nodes. Cilium's eBPF datapath passes it to Envoy, and Envoy routes it to the pods. The nodes stay in private subnets and are not reachable from the internet.

```txt
Internet -> AWS NLB -> Node (NodePort) -> Cilium (eBPF) -> Envoy -> Pod
```

This is the most common and most reliable setup. The entry point is stable and static, and the nodes can be replaced or scaled without touching public IPs or DNS. With an internal NLB, the same setup keeps the Gateway private.

The price is a load balancer to run and pay for, plus one more controller in the cluster: the AWS Load Balancer Controller. We install it next.

## 6. Installing AWS NLB Controller

References:
- https://kubernetes-sigs.github.io/aws-load-balancer-controller/v2.2/deploy/installation/ 

6.1. The IAM OIDC provider (`aws_iam_openid_connect_provider`) already exists. We created it in step 1, because the Cilium operator uses IRSA too.

6.2. Run terraform apply again with the installation of the required resources for controller.

Enable option enable_nlb_iam_permissions in [locals.tf](./terraform/locals.tf). It's done so to be able to show what are the resources needed to be created (I'd say mostly in a studing purposes):

```txt
enable_nlb_iam_permissions = true
```

Run terraform apply again:

```sh
terraform apply
```

6.3. Precreate service account required for the operator.

```sh
ROLE_ARN=$(terraform output -raw nlb_controller_role_arn)
kubectl -n kube-system create serviceaccount aws-load-balancer-controller
kubectl -n kube-system annotate serviceaccount aws-load-balancer-controller \
  "eks.amazonaws.com/role-arn=${ROLE_ARN}" --overwrite
```

6.4. Installing it using helm:

> **Note: IMDS hop limit.** The controller reads the VPC ID and region from the instance metadata service (IMDS) at startup. The node launch template sets the hop limit to `2` (step 3), because with the default `1` a pod's IMDSv2 requests time out. The controller then crashes with `failed to get VPC ID`, and its webhook (`failurePolicy: Fail`) blocks every new `Service`, so the Gateway stays at `Programmed: False`.
>
> To check the value on running nodes:
>
> ```sh
> aws ec2 describe-instances --region $AWS_REGION \
>   --filters "Name=tag:Name,Values=cilium-demo-02-ng" "Name=instance-state-name,Values=running" \
>   --query 'Reservations[].Instances[].[InstanceId,MetadataOptions.HttpPutResponseHopLimit]' --output text
> ```
>
> Docs: [Configure instance metadata options](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/configuring-instance-metadata-options.html), [Controller configuration (`region`, `vpcId`)](https://kubernetes-sigs.github.io/aws-load-balancer-controller/latest/deploy/configurations/)

```sh
helm repo add eks https://aws.github.io/eks-charts
helm install -n kube-system aws-load-balancer-controller \
    eks/aws-load-balancer-controller \
    --version 3.6.2 \
    --set clusterName=$(terraform output -raw cluster_name) \
    --set serviceAccount.create=false \
    --set serviceAccount.name=aws-load-balancer-controller
```

Check that the controller is healthy before you create a Gateway.

1. The pods are `Running` (2 replicas by default):

   ```sh
   kubectl -n kube-system rollout status deploy/aws-load-balancer-controller
   kubectl -n kube-system get pods -l app.kubernetes.io/name=aws-load-balancer-controller
   ```

2. IRSA works. The pod must have the role injected as environment variables:

   ```sh
   kubectl -n kube-system get pod -l app.kubernetes.io/name=aws-load-balancer-controller \
     -o jsonpath='{.items[0].spec.containers[0].env[*].name}'
   ```

   Expect `AWS_ROLE_ARN` and `AWS_WEB_IDENTITY_TOKEN_FILE` in the list. If they are missing, the service account has no role annotation (step 6.3). Create the service account first, then restart the deployment.

3. The webhook has endpoints. It blocks every new `Service` while it has none:

   ```sh
   kubectl -n kube-system get endpoints aws-load-balancer-webhook-service
   ```

4. The logs are clean:

   ```sh
   kubectl -n kube-system logs deploy/aws-load-balancer-controller --tail=20
   ```

   Look for no `error` lines. `AccessDenied` points to the role or its policy. `failed to get VPC ID` points to the IMDS hop limit.

References:

- https://docs.cilium.io/en/stable/network/servicemesh/gateway-api/gateway-api/
- https://docs.aws.amazon.com/eks/latest/userguide/lbc-helm.html
- https://kubernetes-sigs.github.io/aws-load-balancer-controller/





## 7. Configure the Gateway

The Gateway is the entry point for traffic. Cilium sees it and creates a `LoadBalancer` Service. The AWS Load Balancer Controller then turns that Service into an NLB.

References: https://kubernetes.io/docs/concepts/services-networking/gateway/

### Create the namespace and certificate

```sh
kubectl create ns cilium-demo-02
```

We use a self-signed certificate for HTTPS. In production, use cert-manager to issue certificates, or create the secret yourself.

```sh
mkdir -p ./certs
openssl req -x509 -newkey rsa:2048 -nodes -days 365 \
  -keyout ./certs/tls.key -out ./certs/tls.crt \
  -subj "/CN=cilium-demo-02.com" \
  -addext "subjectAltName=DNS:cilium-demo-02.com"

kubectl create secret tls demo-tls \
  --cert=./certs/tls.crt --key=./certs/tls.key \
  -n cilium-demo-02
```

### Create the Gateway

```sh
kubectl apply -f - <<'EOF'
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: cilium-demo-02-gw
  namespace: cilium-demo-02
spec:
  gatewayClassName: cilium
  # Copied by Cilium to the generated LoadBalancer Service and read by the
  # AWS Load Balancer Controller. Without them the NLB is internal.
  infrastructure:
    annotations:
      service.beta.kubernetes.io/aws-load-balancer-type: external
      service.beta.kubernetes.io/aws-load-balancer-scheme: internet-facing
      service.beta.kubernetes.io/aws-load-balancer-nlb-target-type: instance
  listeners:
  - name: http
    protocol: HTTP
    port: 80
    allowedRoutes:
      namespaces:
        from: Same
  - name: https
    protocol: HTTPS
    port: 443
    hostname: cilium-demo-02.com
    tls:
      mode: Terminate
      certificateRefs:
      - kind: Secret
        name: demo-tls
EOF
```

It has two listeners, HTTP on `80` and HTTPS on `443` (TLS terminated at the Gateway). Routes must be in the same namespace (`allowedRoutes.from: Same`).

The `spec.infrastructure.annotations` are copied to the generated Service and read by the load balancer controller:

| Annotation | Why |
|------------|-----|
| `aws-load-balancer-type: external` | The AWS Load Balancer Controller provisions the NLB, not the legacy in-tree cloud provider. |
| `aws-load-balancer-scheme: internet-facing` | The NLB gets public IPs in the public subnets. The controller's default is `internal`, which is reachable only inside the VPC. |
| `aws-load-balancer-nlb-target-type: instance` | The NLB sends traffic to the nodes on the Service NodePort, and Cilium's eBPF passes it to Envoy. `ip` mode does not work here: the Gateway Service has no real pod endpoints. |

Key points:

- The controller picks subnets by tag: `kubernetes.io/role/elb = 1` for an internet-facing NLB, `kubernetes.io/role/internal-elb = 1` for an internal one. Both are set in [network.tf](./terraform/network.tf).
- The scheme of an existing NLB cannot be changed. If the Gateway was created without these annotations, the controller deletes the internal NLB and creates a new one, so the DNS name changes.

### Verify

```sh
kubectl -n cilium-demo-02 get gateway cilium-demo-02-gw
```

```txt
NAME                CLASS    ADDRESS                                 PROGRAMMED   AGE
cilium-demo-02-gw   cilium   k8s-ciliumde-*.<region>.amazonaws.com   True         24m
```

`PROGRAMMED: True` means Cilium created the Service and the load balancer controller created the NLB. The `ADDRESS` is the NLB DNS name. It can take a few minutes to appear.

## 8. Deploy a demo application and route traffic to it

A simple nginx that answers every request with the pod hostname. The container command writes a one-line nginx config and starts nginx. With 2 replicas, the hostname changes between requests, so we can see load balancing through the Gateway.

```sh
kubectl apply -f - <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: nginx-demo
  namespace: cilium-demo-02
spec:
  replicas: 2
  selector:
    matchLabels:
      app: nginx-demo
  template:
    metadata:
      labels:
        app: nginx-demo
    spec:
      containers:
      - name: nginx
        image: nginx:1.27
        ports:
        - containerPort: 80
        command: ["/bin/sh", "-c"]
        args:
        - |
          echo 'server { listen 80; default_type text/plain; location / { return 200 "Hello from pod: $hostname\n"; } }' > /etc/nginx/conf.d/default.conf && exec nginx -g 'daemon off;'
---
apiVersion: v1
kind: Service
metadata:
  name: nginx-demo
  namespace: cilium-demo-02
spec:
  selector:
    app: nginx-demo
  ports:
  - port: 80
    targetPort: 80
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: nginx-demo
  namespace: cilium-demo-02
spec:
  parentRefs:
  - name: cilium-demo-02-gw
  hostnames:
  - "cilium-demo-02.com"
  rules:
  - matches:
    - path:
        type: PathPrefix
        value: /
    backendRefs:
    - name: nginx-demo
      port: 80
EOF
```

The HTTPRoute must be in the same namespace as the Gateway, because the Gateway listeners use `allowedRoutes.from: Same`.

Call the app through the Gateway. The domain is not in DNS, so we pass the `Host` header:

```sh
GW_ADDR=$(kubectl -n cilium-demo-02 get gateway cilium-demo-02-gw -o jsonpath='{.status.addresses[0].value}')
GW_IP=$(dig +short "${GW_ADDR}" | head -1)
```

```sh
curl -s -H "Host: cilium-demo-02.com" "http://${GW_ADDR}"

curl -k --resolve "cilium-demo-02.com:443:${GW_IP}" https://cilium-demo-02.com/
```

Expected output:

```txt
Hello from pod: nginx-demo-6c8d9f7b5d-x2k4q
Hello from pod: nginx-demo-6c8d9f7b5d-p7m2n
```

### Bonus track

#### Redirect HTTP to HTTPS

Right now the app answers on both ports. Let's send everyone from `80` to `443`. In Gateway API this is a `RequestRedirect` filter on a route that is attached to the HTTP listener only.

First, attach the app route to the HTTPS listener only. Otherwise both routes would match on port `80` and compete:

```sh
kubectl -n cilium-demo-02 patch httproute nginx-demo --type=json \
  -p='[{"op":"add","path":"/spec/parentRefs/0/sectionName","value":"https"}]'
```

Then add the redirect route on the HTTP listener:

```sh
kubectl apply -f - <<'EOF'
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: http-to-https
  namespace: cilium-demo-02
spec:
  parentRefs:
  - name: cilium-demo-02-gw
    sectionName: http
  hostnames:
  - "cilium-demo-02.com"
  rules:
  - filters:
    - type: RequestRedirect
      requestRedirect:
        scheme: https
        statusCode: 301
EOF
```

`sectionName` picks the listener by its name in the Gateway. Without a `port`, the redirect uses the default port of the scheme, `443`.

Check it. The first call should return `301` with a `Location: https://cilium-demo-02.com/` header, and the second should still return the app:

```sh
curl -si -H "Host: cilium-demo-02.com" "http://${GW_ADDR}" | head -5

curl -k --resolve "cilium-demo-02.com:443:${GW_IP}" https://cilium-demo-02.com/
```

Docs: [HTTP redirects and rewrites](https://gateway-api.sigs.k8s.io/guides/http-redirect-rewrite/)

#### Enable Envoy access logs

Cilium runs Envoy to handle Gateway traffic. Its access logs are off by default. You turn them on with a `CiliumGatewayClassConfig`, which the `GatewayClass` points to. The settings apply to every Gateway of that class, and the logs go to the Envoy stdout.

Create the config. It writes JSON logs for HTTP traffic. The `gateway` field uses `%CILIUM_GATEWAY_NAMESPACE%/%CILIUM_GATEWAY_NAME%` to show which Gateway handled the request:

```sh
kubectl apply -f - <<'EOF'
apiVersion: cilium.io/v2alpha1
kind: CiliumGatewayClassConfig
metadata:
  name: cilium
  namespace: default
spec:
  telemetry:
    accessLogs:
    - format: JSON
      json:
        gateway: "%CILIUM_GATEWAY_NAMESPACE%/%CILIUM_GATEWAY_NAME%"
        start_time: "%START_TIME%"
        method: "%REQUEST_HEADER(:METHOD)%"
        path: "%REQUEST_HEADER(X-ENVOY-ORIGINAL-PATH?:PATH)%"
        protocol: "%PROTOCOL%"
        response_code: "%RESPONSE_CODE%"
        response_flags: "%RESPONSE_FLAGS%"
        bytes_received: "%BYTES_RECEIVED%"
        bytes_sent: "%BYTES_SENT%"
        duration: "%DURATION%"
        authority: "%REQUEST_HEADER(:AUTHORITY)%"
        upstream_host: "%UPSTREAM_HOST%"
EOF
```

Point the `GatewayClass` to it:

```sh
kubectl apply -f - <<'EOF'
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata:
  name: cilium
spec:
  controllerName: io.cilium/gateway-controller
  parametersRef:
    group: cilium.io
    kind: CiliumGatewayClassConfig
    name: cilium
    namespace: default
EOF
```

Check that the config is accepted, send a request, and look at the Envoy logs:

```sh
kubectl get ciliumgatewayclassconfig cilium

curl -k --resolve "cilium-demo-02.com:443:${GW_IP}" https://cilium-demo-02.com/

kubectl -n kube-system logs -l app.kubernetes.io/name=cilium-envoy,app.kubernetes.io/part-of=cilium | grep cilium-demo-02/cilium-demo-02-gw
```

You should see a JSON line with `"gateway":"cilium-demo-02/cilium-demo-02-gw"` and `"response_code":200`. With 2 nodes, the log is in the Envoy pod on the node that received the request.

Options worth knowing:

- `format` is required: `Text` or `JSON`. If you skip the `text` or `json` field, Cilium uses a default template.
- `targets` selects the traffic: `HTTP` (the default) or `TCP`, which includes TLS passthrough.
- Each entry in `accessLogs` writes its own log line, so duplicate entries mean duplicate logs.

Docs: [Cilium Gateway API access logs](https://docs.cilium.io/en/latest/network/servicemesh/gateway-api/access-logs/)


## Conclusion

In this lab we built a working entry point to an EKS cluster with Cilium at the center:

- **One component, many jobs.** Cilium gave us pod networking with VPC-native IPs, replaced kube-proxy, and implemented the Gateway API with Envoy.
- **Native AWS networking.** In ENI mode with native routing, pods get real VPC IPs and traffic goes straight through the VPC, without tunnels.
- **Least privilege by design.** Only `cilium-operator` talks to the EC2 API, so we gave it its own IAM role instead of widening the node role.
- **Modern traffic management.** One Gateway handled HTTPS, an HTTP to HTTPS redirect and access logs, all with standard Kubernetes resources.

> **Cilium: one eBPF layer for networking, load balancing, security and visibility. Powerful enough to replace several tools, and simple enough to start in an afternoon.**

We only touched the surface. Network policies from L3 to L7, Hubble observability, pod-to-pod encryption and service mesh features are all in the same project. If you work with Kubernetes, Cilium deserves your attention.

## Destroy stack

```sh
kubectl -n cilium-demo-02 delete httproute nginx-demo
kubectl -n cilium-demo-02 delete gateway cilium-demo-02-gw
kubectl delete ns cilium-demo-02
```

Waiting untill controller removes load balancer! We have to be ensure that lb was removed:

```sh
aws elbv2 describe-load-balancers --region $AWS_REGION \
  --query 'LoadBalancers[?starts_with(LoadBalancerName, `k8s-`)].[LoadBalancerName,State.Code]' \
  --output text
```

Uninstalling load balancer controller:

```sh
helm uninstall aws-load-balancer-controller -n kube-system
```

Destroying the infrastructure. Run it from `02-cilium-demo/terraform`, after the load balancer is gone:

```sh
terraform destroy
```
