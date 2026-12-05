[English](./README.md) | **Русский**

# Лаб 02 · Cilium на Amazon EKS с включённым Gateway API

В этой лабораторной вы создадите EKS-кластер с двумя Spot-воркерами. Cilium отвечает за сеть подов и заменяет kube-proxy, а сервисы вы публикуете через Cilium Gateway API. AWS Load Balancer Controller создаёт AWS load balancer, который отправляет трафик на gateway. Аддон EKS CoreDNS обеспечивает service discovery.

## Окружение

| Software | Version |
|----------|---------|
| EKS      | 1.37    |
| Cilium   | 1.20+   |

## Требования

- Terraform 1.10 или новее, AWS CLI, Helm 3.10 или новее и kubectl.
- AWS credentials. Используйте одну и ту же IAM-идентичность для Terraform и kubectl: при создании кластера EKS даёт именно ей права cluster admin.
- AWS-регион как минимум с двумя Availability Zones. В Terraform-коде регион не прописан жёстко. Он берётся из вашей AWS-конфигурации, поэтому задайте его один раз в shell, и все команды ниже его подхватят:

  ```sh
  export AWS_REGION="eu-north-1"   # любой регион на ваш вкус, у меня это eu-north-1
  ```

- S3 backend, настроенный по [инструкции из репозитория](../README.md). Backend тоже читает регион из `AWS_REGION`, поэтому bucket должен находиться в этом регионе. Для этой лабораторной используйте `cilium-demo-02/terraform.tfstate` как ключ state.

### 0. Зачем вообще Cilium?

Cilium это CNI для Kubernetes, получивший статус CNCF graduated. Он использует eBPF в ядре Linux, поэтому сеть, безопасность и observability работают быстро, без iptables и sidecar-прокси. Можно выбирать между overlay и native routing, а замена kube-proxy лучше подходит для больших кластеров.

В Cilium также есть поддержка Ingress и Gateway API, сильные network policies на основе identity (от L3 до L7, включая DNS) и опциональное шифрование трафика между подами. Для наблюдаемости Hubble показывает потоки трафика и решения политик без изменений в ваших приложениях.

<details>
<summary>Не работали с AWS? Как поды получают права в AWS (нажмите, чтобы открыть)</summary>

Иногда поду нужно вызывать AWS API. Здесь `cilium-operator` создаёт сетевые интерфейсы, а AWS Load Balancer Controller создаёт балансировщики. По умолчанию у пода нет прав в AWS, поэтому мы выдаём их через IAM role. Есть три распространённых способа:

1. **Node role.** Политика прикрепляется к IAM role воркер-ноды. Это просто, но права получают все поды на ноде, даже те, которым они не нужны. Подходит для быстрого демо, но не для production.
2. **IRSA (IAM roles for service accounts).** У каждого workload своя роль. Роль доверяет одному Kubernetes service account, а мы добавляем в этот service account аннотацию с ARN роли (`eks.amazonaws.com/role-arn`). Для этого IAM нужен OIDC provider кластера, чтобы доверять токенам кластера.
3. **EKS Pod Identity.** Та же идея, но роль связывается с service account вызовом EKS API. Нужен аддон `eks-pod-identity-agent`, но не нужны ни OIDC provider, ни аннотация.

Вопросы безопасности:

- **Node role.** Любой под, который может обратиться к instance metadata service (IMDS), может прочитать credentials ноды. Если взломано одно приложение, атакующий получает права всей ноды. Hop limit IMDS, равный `1`, закрывает доступ подов к IMDS, но в этой лабораторной используется `2` (см. шаг 3). Поэтому у node role здесь нет прав на ENI.
- **IRSA.** Credentials короткоживущие и выдаются на каждый под. Trust policy роли должна жёстко указывать namespace и service account (условие `sub`). Если его пропустить, роль сможет принять любой service account в кластере. Тот, кто может создавать поды с этим service account, тоже получает роль, поэтому защищайте это через RBAC.
- **EKS Pod Identity.** Trust policy называет только `pods.eks.amazonaws.com`, поэтому нет настройки OIDC под конкретный кластер, в которой можно ошибиться. Связь роли и service account управляется через EKS API, так что IAM-админы и админы кластера могут быть разными командами. Одну и ту же роль можно использовать в разных кластерах.
- **Все три.** Контейнеры не являются границей безопасности. Поды на одной ноде делят одно ядро, поэтому делайте политики как можно уже.

В вариантах 2 и 3 права получают только поды, которые используют этот service account. Это соответствует принципу наименьших привилегий.

В этой лабораторной IRSA используется и для Cilium operator, и для AWS Load Balancer Controller. Terraform создаёт OIDC provider и роли, а следующие шаги добавляют аннотации в service accounts.

Docs: [IAM roles for service accounts](https://docs.aws.amazon.com/eks/latest/userguide/iam-roles-for-service-accounts.html), [EKS Pod Identity](https://docs.aws.amazon.com/eks/latest/userguide/pod-identities.html)

</details>

## 1. Подготовка

Начинаем только с control plane, а воркеры добавим после установки Cilium. Это проблема курицы и яйца. Без CNI ноды никогда не становятся `Ready`, поэтому Terraform долго ждёт node group и в конце падает с ошибкой. Если разделить apply на две части, этого ожидания не будет.

### Создайте control plane

В [locals.tf](./terraform/locals.tf) пока выключите воркер и права для NLB:

```txt
is_eks_initialized         = false
enable_nlb_iam_permissions = false
```

Затем выполните из `02-cilium-demo/terraform`. Если вы в корне репозитория:

```sh
cd 02-cilium-demo/terraform
```

```sh
terraform init
terraform apply
```

Что Terraform создаёт при первом apply:

- VPC с одной публичной и двумя приватными подсетями в разных AZ, плюс NAT gateway.
- EKS-кластер `cilium-demo-02` с IAM-ролями для control plane и для нод.
- IAM OIDC provider и отдельную IAM-роль для `cilium-operator` (см. "IAM-роли" на шаге 3).

Важные моменты:

- `bootstrap_self_managed_addons = false` отключает стандартные `vpc-cni` и `kube-proxy`. Cilium заменяет оба.
- Режим доступа `API`, а идентичность, которая запускает Terraform, становится cluster admin.
- Нод пока нет, и это сделано намеренно. Без CNI нода присоединилась бы со статусом `Not Ready`.

### Настройте kubectl

```sh
aws eks update-kubeconfig --region $AWS_REGION --name cilium-demo-02
kubectl cluster-info
```

## 2. Установка Cilium

Cilium можно установить через Cilium CLI или через Helm. В лабе 01 использовался CLI. Здесь мы берём Helm, чтобы все настройки были на виду и их было легко менять.

Cilium работает здесь в режиме AWS ENI с native routing и заменяет kube-proxy. Запускайте команду из `02-cilium-demo/terraform`, потому что она читает Terraform outputs:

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

Нод пока нет, поэтому поды остаются в `Pending`, пока воркер не присоединится на следующем шаге. Так и должно быть.

Helm values:

| Option | Что делает |
|--------|------------|
| `eni.enabled=true` | Включает режим AWS ENI. Поды получают VPC-native IP от Elastic Network Interfaces. |
| `ipam.mode=eni` | IP подов берутся из ENI, подключённых к ноде, а не из cluster-pool CIDR. |
| `egressMasqueradeInterfaces=eth+` | NAT для исходящего трафика на `eth0`, `eth1` и так далее. `eth+` покрывает и дополнительные ENI. |
| `routingMode=native` | Без VXLAN и Geneve. Трафик маршрутизируется напрямую через VPC. |
| `kubeProxyReplacement=true` | Балансировкой Service занимается Cilium через eBPF, а не kube-proxy. |
| `k8sServiceHost` | Hostname EKS API без `https://`. Без kube-proxy Cilium нужен он, чтобы достучаться до API server. |
| `k8sServicePort=443` | Порт, на котором EKS отдаёт API. |
| `serviceAccounts.operator.annotations` | Связывает service account `cilium-operator` с его собственной IAM-ролью (IRSA). Она нужна оператору для управления ENI. |

Ссылки:
- https://github.com/cilium/cilium/releases
- https://cilium.io/blog/2025/06/19/eks-eni-install/
- https://docs.cilium.io/en/stable/installation/k8s-install-helm/

## 3. Добавляем воркер-ноды

Cilium установлен, поэтому ноды теперь могут стать `Ready`. В [locals.tf](./terraform/locals.tf) включите воркер:

```txt
is_eks_initialized = true
```

Затем снова выполните terraform apply из `02-cilium-demo/terraform`:

```sh
terraform apply
```

Что создаёт Terraform:

- Managed node group из 2 Spot-воркеров `t3.small` в приватных подсетях, созданных из launch template.
- Аддоны EKS: `coredns`, `metrics-server` и `eks-node-monitoring-agent`.

Когда ноды присоединяются, Cilium operator подключает к ним ENI и раздаёт IP для подов. После этого `Pending`-поды запускаются.

> **Заметка:** launch template ([eks.tf](./terraform/eks.tf)) выставляет IMDS hop limit равным `2` вместо значения по умолчанию `1`. Это понадобится подам позже. Причина объясняется при установке AWS Load Balancer Controller.

### IAM-роли

Terraform создаёт три роли:

| Роль | Политика | Назначение |
|------|----------|------------|
| Cluster | `AmazonEKSClusterPolicy` | Control plane управляет ресурсами AWS |
| Node | `AmazonEKSWorkerNodePolicy` | Нода регистрируется в кластере |
| Node | `AmazonEC2ContainerRegistryReadOnly` | Нода скачивает образы аддонов из ECR |
| `cilium-operator` | `AmazonEKS_CNI_Policy` | Cilium управляет ENI и IP подов |

Последнюю роль стоит запомнить. В режиме ENI `cilium-operator` вызывает EC2 API, чтобы создавать ENI и назначать приватные IP, которые становятся IP подов.

Мы даём ему отдельную роль через IRSA, а не через node role. Принять её может только service account `kube-system/cilium-operator` (см. `iam.tf`). Остальные поды на ноде прав на ENI не получают. Helm-флаг из шага 2 связывает service account с ролью.

Если роли нет или она не привязана:

- оператор падает с `UnauthorizedOperation`
- агент пишет в лог `Waiting for cidr pool to become available`
- нода сохраняет taint `node.cilium.io/agent-not-ready`
- CoreDNS и metrics-server остаются в `Pending`

> **Заметка:** более простой вариант для демо это прикрепить `AmazonEKS_CNI_Policy` к node role. Он работает, но тогда каждый под на ноде сможет использовать права на ENI.

Docs: [Cilium ENI IPAM: required privileges](https://docs.cilium.io/en/stable/network/concepts/ipam/eni/#required-privileges) (оператор это единственный компонент, который обращается к EC2 API), [IAM roles for service accounts](https://docs.aws.amazon.com/eks/latest/userguide/iam-roles-for-service-accounts.html)

### Проверка

```sh
kubectl -n kube-system get pods
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status --brief
```

Для подробного вывода уберите `--brief`:

```sh
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status
```

На что смотреть:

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

## 4. Включаем Cilium Gateway API

Gateway API это преемник Ingress. Cilium реализует его через свой Envoy proxy, поэтому ничего дополнительного в кластере запускать не нужно. Cilium нужны три вещи:

- Замена kube-proxy. Мы включили её на шаге 2.
- CRD Gateway API, установленные до запуска Cilium operator.
- Возможность создавать Services типа `LoadBalancer`. Её мы добавим на шаге с load balancer controller.

### Установите CRD

Cilium 1.20 поддерживает Gateway API `v1.6.3`, поэтому ставим эту версию (standard channel):

```sh
kubectl apply --server-side -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.6.3/standard-install.yaml
```

### Включите его в Cilium

```sh
export CILIUM_VERSION="1.20.4"

helm upgrade cilium oci://quay.io/cilium/charts/cilium \
  --version "${CILIUM_VERSION}" \
  --namespace kube-system \
  --reuse-values \
  --set gatewayAPI.enabled=true
```

`--reuse-values` сохраняет настройки с шага 2, включая аннотацию с ролью оператора.

Оператор ищет CRD только при старте, поэтому перезапустите его и агентов:

```sh
kubectl rollout restart -n kube-system deploy/cilium-operator
kubectl rollout restart -n kube-system ds/cilium
```

### Проверка

Дождитесь, пока поды вернутся, затем проверьте GatewayClass:

```sh
kubectl get gatewayclasses.gateway.networking.k8s.io
```

```txt
NAME     CONTROLLER                     ACCEPTED   AGE
cilium   io.cilium/gateway-controller   True       2m34s
```

`ACCEPTED: True` означает, что Cilium готов обрабатывать Gateways.

Ссылки:
- https://docs.cilium.io/en/stable/network/servicemesh/gateway-api/gateway-api/
- https://gateway-api.sigs.k8s.io/guides/getting-started/introduction/

## 5. Выбираем, как трафик попадает в кластер

Перед созданием Gateway нужно решить, как North-South трафик (из интернета к нашим подам) будет до него доходить. Есть три распространённых способа.

### Вариант A: публичные ноды, Gateway на NodePort

Ноды находятся в публичных подсетях. Cilium (Envoy) доступен через Service типа `NodePort`, а security group нод открывает этот порт (по умолчанию 30000-32767) в интернет. Балансировщик создавать и поддерживать не нужно.

### Вариант B: публичные ноды, Envoy в host network

Ноды тоже в публичных подсетях, но Envoy слушает напрямую порты ноды, например 80 и 443. Это режим host network в Gateway API, и Service типа `LoadBalancer` не создаётся. Трафик приходит на публичный IP ноды, а Envoy направляет его на нужный backend.

A и B подходят для небольших установок с ограниченным бюджетом:

- личные лабы, демо и учебные кластеры
- dev, test и недолговечные preview-окружения
- кластеры из одной ноды и edge-кластеры
- ранние MVP, где важна каждая фиксированная ежемесячная трата

Недостатки у обоих одинаковые:

- Ноды доступны из интернета, поэтому поверхность атаки больше.
- Точка входа это публичный IP ноды. Если ноду заменили (прерывание Spot, обновление, масштабирование), IP меняется, и DNS должен за ним последовать.
- Нет managed health checks и нет точки входа с поддержкой нескольких AZ.
- В варианте B порты на ноде должны быть свободны, поэтому один порт на ноде может использовать только один Gateway.

### Вариант C: балансировщик перед кластером (наш выбор)

Балансировщик принимает трафик из интернета и пересылает его на ноды. eBPF datapath Cilium передаёт его в Envoy, а Envoy направляет в поды. Ноды остаются в приватных подсетях и недоступны из интернета.

```txt
Internet -> AWS NLB -> Node (NodePort) -> Cilium (eBPF) -> Envoy -> Pod
```

Это самая распространённая и надёжная схема. Точка входа стабильная и статичная, а ноды можно заменять и масштабировать, не трогая публичные IP и DNS. С внутренним NLB та же схема оставляет Gateway приватным.

Цена вопроса: балансировщик, который нужно запускать и оплачивать, и ещё один контроллер в кластере, AWS Load Balancer Controller. Его мы ставим дальше.

## 6. Установка AWS NLB Controller

Ссылки:
- https://kubernetes-sigs.github.io/aws-load-balancer-controller/v2.2/deploy/installation/

6.1. IAM OIDC provider (`aws_iam_openid_connect_provider`) уже существует. Мы создали его на шаге 1, потому что Cilium operator тоже использует IRSA.

6.2. Ещё раз выполните terraform apply, чтобы создать ресурсы, нужные контроллеру.

Включите опцию `enable_nlb_iam_permissions` в [locals.tf](./terraform/locals.tf). Это сделано отдельно, чтобы показать, какие ресурсы нужно создавать (в основном в учебных целях):

```txt
enable_nlb_iam_permissions = true
```

Запустите terraform apply ещё раз:

```sh
terraform apply
```

6.3. Заранее создайте service account, нужный контроллеру.

```sh
ROLE_ARN=$(terraform output -raw nlb_controller_role_arn)
kubectl -n kube-system create serviceaccount aws-load-balancer-controller
kubectl -n kube-system annotate serviceaccount aws-load-balancer-controller \
  "eks.amazonaws.com/role-arn=${ROLE_ARN}" --overwrite
```

6.4. Установка через helm:

> **Заметка: IMDS hop limit.** При старте контроллер читает VPC ID и регион из instance metadata service (IMDS). Launch template нод выставляет hop limit равным `2` (шаг 3), потому что при значении по умолчанию `1` запросы IMDSv2 от пода зависают по таймауту. Тогда контроллер падает с `failed to get VPC ID`, а его webhook (`failurePolicy: Fail`) блокирует создание любых новых `Service`, и Gateway остаётся в `Programmed: False`.
>
> Чтобы проверить значение на работающих нодах:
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

Убедитесь, что контроллер работает нормально, прежде чем создавать Gateway.

1. Поды в статусе `Running` (по умолчанию 2 реплики):

   ```sh
   kubectl -n kube-system rollout status deploy/aws-load-balancer-controller
   kubectl -n kube-system get pods -l app.kubernetes.io/name=aws-load-balancer-controller
   ```

2. IRSA работает. В поде должна быть внедрена роль в виде переменных окружения:

   ```sh
   kubectl -n kube-system get pod -l app.kubernetes.io/name=aws-load-balancer-controller \
     -o jsonpath='{.items[0].spec.containers[0].env[*].name}'
   ```

   В списке должны быть `AWS_ROLE_ARN` и `AWS_WEB_IDENTITY_TOKEN_FILE`. Если их нет, у service account нет аннотации с ролью (шаг 6.3). Сначала создайте service account, затем перезапустите deployment.

3. У webhook есть endpoints. Пока их нет, он блокирует создание любых новых `Service`:

   ```sh
   kubectl -n kube-system get endpoints aws-load-balancer-webhook-service
   ```

4. В логах нет ошибок:

   ```sh
   kubectl -n kube-system logs deploy/aws-load-balancer-controller --tail=20
   ```

   В выводе не должно быть строк с `error`. `AccessDenied` указывает на роль или её политику. `failed to get VPC ID` указывает на IMDS hop limit.

Ссылки:

- https://docs.cilium.io/en/stable/network/servicemesh/gateway-api/gateway-api/
- https://docs.aws.amazon.com/eks/latest/userguide/lbc-helm.html
- https://kubernetes-sigs.github.io/aws-load-balancer-controller/

## 7. Настройка Gateway

Gateway это точка входа для трафика. Cilium видит его и создаёт Service типа `LoadBalancer`. Затем AWS Load Balancer Controller превращает этот Service в NLB.

Ссылка: https://kubernetes.io/docs/concepts/services-networking/gateway/

### Создайте namespace и сертификат

```sh
kubectl create ns cilium-demo-02
```

Для HTTPS мы используем самоподписанный сертификат. В production используйте cert-manager для выпуска сертификатов или создавайте secret вручную.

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

### Создайте Gateway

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

У Gateway два listener: HTTP на `80` и HTTPS на `443` (TLS терминируется на Gateway). Routes должны находиться в том же namespace (`allowedRoutes.from: Same`).

`spec.infrastructure.annotations` копируются в созданный Service, и их читает load balancer controller:

| Annotation | Зачем |
|------------|-------|
| `aws-load-balancer-type: external` | NLB создаёт AWS Load Balancer Controller, а не устаревший in-tree cloud provider. |
| `aws-load-balancer-scheme: internet-facing` | NLB получает публичные IP в публичных подсетях. По умолчанию у контроллера `internal`, то есть доступ только внутри VPC. |
| `aws-load-balancer-nlb-target-type: instance` | NLB отправляет трафик на ноды, на NodePort этого Service, а eBPF в Cilium передаёт его в Envoy. Режим `ip` здесь не работает: у Service Gateway нет настоящих endpoints из подов. |

Важные моменты:

- Контроллер выбирает подсети по тегам: `kubernetes.io/role/elb = 1` для NLB с выходом в интернет, `kubernetes.io/role/internal-elb = 1` для внутреннего. Оба тега заданы в [network.tf](./terraform/network.tf).
- Scheme существующего NLB изменить нельзя. Если Gateway был создан без этих аннотаций, контроллер удалит внутренний NLB и создаст новый, поэтому DNS-имя изменится.

### Проверка

```sh
kubectl -n cilium-demo-02 get gateway cilium-demo-02-gw
```

```txt
NAME                CLASS    ADDRESS                                 PROGRAMMED   AGE
cilium-demo-02-gw   cilium   k8s-ciliumde-*.<region>.amazonaws.com   True         24m
```

`PROGRAMMED: True` означает, что Cilium создал Service, а load balancer controller создал NLB. `ADDRESS` это DNS-имя NLB. Оно может появиться не сразу, а через несколько минут.

## 8. Деплоим демо-приложение и направляем на него трафик

Простой nginx, который на каждый запрос отвечает именем пода. Команда контейнера записывает однострочный конфиг nginx и запускает nginx. При 2 репликах имя пода меняется от запроса к запросу, так что мы видим балансировку через Gateway.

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

HTTPRoute должен находиться в том же namespace, что и Gateway, потому что listener Gateway используют `allowedRoutes.from: Same`.

Обратимся к приложению через Gateway. Домена нет в DNS, поэтому передаём заголовок `Host`:

```sh
GW_ADDR=$(kubectl -n cilium-demo-02 get gateway cilium-demo-02-gw -o jsonpath='{.status.addresses[0].value}')
GW_IP=$(dig +short "${GW_ADDR}" | head -1)
```

```sh
curl -s -H "Host: cilium-demo-02.com" "http://${GW_ADDR}"

curl -k --resolve "cilium-demo-02.com:443:${GW_IP}" https://cilium-demo-02.com/
```

Ожидаемый вывод:

```txt
Hello from pod: nginx-demo-6c8d9f7b5d-x2k4q
Hello from pod: nginx-demo-6c8d9f7b5d-p7m2n
```

### Бонус

#### Редирект с HTTP на HTTPS

Сейчас приложение отвечает на обоих портах. Давайте отправим всех с `80` на `443`. В Gateway API для этого используется фильтр `RequestRedirect` на route, который привязан только к HTTP listener.

Сначала привяжите route приложения только к HTTPS listener. Иначе оба route будут совпадать на порту `80` и конфликтовать:

```sh
kubectl -n cilium-demo-02 patch httproute nginx-demo --type=json \
  -p='[{"op":"add","path":"/spec/parentRefs/0/sectionName","value":"https"}]'
```

Затем добавьте route с редиректом на HTTP listener:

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

`sectionName` выбирает listener по его имени в Gateway. Если `port` не указан, редирект использует порт по умолчанию для этой схемы, то есть `443`.

Проверьте. Первый вызов должен вернуть `301` с заголовком `Location: https://cilium-demo-02.com/`, а второй по-прежнему должен вернуть ответ приложения:

```sh
curl -si -H "Host: cilium-demo-02.com" "http://${GW_ADDR}" | head -5

curl -k --resolve "cilium-demo-02.com:443:${GW_IP}" https://cilium-demo-02.com/
```

Docs: [HTTP redirects and rewrites](https://gateway-api.sigs.k8s.io/guides/http-redirect-rewrite/)

#### Включаем access logs в Envoy

Cilium запускает Envoy для обработки трафика Gateway. Его access logs по умолчанию выключены. Включаются они через `CiliumGatewayClassConfig`, на который ссылается `GatewayClass`. Настройки применяются ко всем Gateway этого класса, а логи пишутся в stdout Envoy.

Создайте конфиг. Он пишет JSON-логи для HTTP-трафика. Поле `gateway` с `%CILIUM_GATEWAY_NAMESPACE%/%CILIUM_GATEWAY_NAME%` показывает, какой Gateway обработал запрос:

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

Укажите `GatewayClass` на него:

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

Проверьте, что конфиг принят, отправьте запрос и посмотрите логи Envoy:

```sh
kubectl get ciliumgatewayclassconfig cilium

curl -k --resolve "cilium-demo-02.com:443:${GW_IP}" https://cilium-demo-02.com/

kubectl -n kube-system logs -l app.kubernetes.io/name=cilium-envoy,app.kubernetes.io/part-of=cilium | grep cilium-demo-02/cilium-demo-02-gw
```

Вы должны увидеть JSON-строку с `"gateway":"cilium-demo-02/cilium-demo-02-gw"` и `"response_code":200`. При 2 нодах лог будет в поде Envoy на той ноде, которая получила запрос.

Полезные опции:

- `format` обязателен: `Text` или `JSON`. Если не указать поле `text` или `json`, Cilium использует шаблон по умолчанию.
- `targets` выбирает тип трафика: `HTTP` (по умолчанию) или `TCP`, куда входит TLS passthrough.
- Каждая запись в `accessLogs` пишет свою строку лога, поэтому дублирующиеся записи дают дублирующиеся логи.

Docs: [Cilium Gateway API access logs](https://docs.cilium.io/en/latest/network/servicemesh/gateway-api/access-logs/)

## Заключение

В этой лабораторной мы собрали рабочую точку входа в EKS-кластер с Cilium в центре:

- **Один компонент, много задач.** Cilium дал сеть подов с VPC-native IP, заменил kube-proxy и реализовал Gateway API через Envoy.
- **Нативная сеть AWS.** В режиме ENI с native routing поды получают настоящие IP из VPC, а трафик идёт напрямую через VPC, без туннелей.
- **Наименьшие привилегии по умолчанию.** К EC2 API обращается только `cilium-operator`, поэтому мы дали ему отдельную IAM-роль вместо расширения node role.
- **Современное управление трафиком.** Один Gateway обработал HTTPS, редирект с HTTP на HTTPS и access logs, и всё это стандартными ресурсами Kubernetes.

> **Cilium: один eBPF-слой для сети, балансировки, безопасности и наблюдаемости. Достаточно мощный, чтобы заменить несколько инструментов, и достаточно простой, чтобы начать за один вечер.**

Мы лишь коснулись поверхности. Network policies от L3 до L7, наблюдаемость через Hubble, шифрование трафика между подами и возможности service mesh есть в том же проекте. Если вы работаете с Kubernetes, Cilium определённо заслуживает вашего внимания.

## Удаление стенда

```sh
kubectl -n cilium-demo-02 delete httproute nginx-demo
kubectl -n cilium-demo-02 delete gateway cilium-demo-02-gw
kubectl delete ns cilium-demo-02
```

Дождитесь, пока контроллер удалит балансировщик. Нужно убедиться, что он действительно удалён:

```sh
aws elbv2 describe-load-balancers --region $AWS_REGION \
  --query 'LoadBalancers[?starts_with(LoadBalancerName, `k8s-`)].[LoadBalancerName,State.Code]' \
  --output text
```

Удаление load balancer controller:

```sh
helm uninstall aws-load-balancer-controller -n kube-system
```

Удаление инфраструктуры. Запускайте из `02-cilium-demo/terraform`, когда балансировщик уже удалён:

```sh
terraform destroy
```
