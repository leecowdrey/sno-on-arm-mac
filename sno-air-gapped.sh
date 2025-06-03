#!/bin/bash
RETVAL=0
CLI_PATH=$(dirname "$(realpath $0)")
CLI_NAME="${0##*/}"
SSE_CONFIG=$(realpath ${CLI_PATH}/../config/global.yaml)
source ${CLI_PATH}/common.sh
alert "SNO"

# ensure root and have initial tools and config
[[ $(id -u) -ne 0 ]] && exit 1
which yq &>/dev/null || install_yq
[[ -f "${SSE_CONFIG}" ]] || exit 1

# install OpenShift clients
which oc &>/dev/null || install_oclient
which openshift-install &>/dev/null || install_ocplatform

# check we have pod ID
if [ $# -ne 2 ] ; then
  RETVAL=1
  error "- fail, supply pod id as 1st, pod IPv4 address as 2nd parameters"
  exit ${RETVAL}
fi

# prep
OC_VERSION=$(yq -r ".repositories.openshift.version" ${SSE_CONFIG})
OC_ARCHITECTURE=$(yq -r ".repositories.openshift.architecture" ${SSE_CONFIG})
RHCOS_FILE="rhcos-${OC_VERSION}-${OC_ARCHITECTURE,,}-live.${OC_ARCHITECTURE,,}.iso"

# new pod node details
POD_NODE_ID="${1,,}"
POD_NODE_IP="${2,,}"
[[ -z "${POD_NODE_ID}" ]] && exit 1
[[ -z "${POD_NODE_IP}" ]] && exit 1
POD_ISO_FILE="${POD_NODE_ID,,}.iso"
POD_IGNITION_FILE="${POD_NODE_ID,,}.ign"

# ensure ocp folder exists
[[ -d ~/ocp ]] && rm -R -f ~/ocp
mkdir ~/ocp &>/dev/null

# Build pod specific OpenShift RHCOS
which coreos-installer &>/dev/null || install_coreosInstaller
doing "- Building OpenShift RHCOS metadata"
OC_SSHKEY=$(yq -r ".pod.openshift.defaults.sshKeys" ${SSE_CONFIG})
OC_PULL_SECRET=$(yq -r ".repositories.openshift.secret" ${SSE_CONFIG})
OC_NET_BASE_DOMAIN=$(yq -r ".networks.baseDomain" ${SSE_CONFIG})
OC_CN_CIDR=$(yq -r ".networks.openshift.clusterNetwork.cidr" ${SSE_CONFIG})
OC_CN_HOST_PREFIX=$(yq -r ".networks.openshift.clusterNetwork.hostPrefix" ${SSE_CONFIG})
OC_MN_CIDR=$(yq -r ".networks.openshift.machineNetwork.cidr" ${SSE_CONFIG})
OC_MN_TYPE=$(yq -r ".networks.openshift.machineNetwork.networkType" ${SSE_CONFIG})
OC_SN_CIDR=$(yq -r ".networks.openshift.serviceNetwork.cidr" ${SSE_CONFIG})
BUTANE_VERSION=$(yq -r ".repositories.openshift.butane.version" ${SSE_CONFIG})
POD_OC_ARCHITECTURE=$(yq -r ".pod.openshift.architecture" ${SSE_CONFIG})
POD_NODE_INSTALL_DISK=$(yq -r ".pod.openshift.installationDisk" ${SSE_CONFIG})
pushd ~/ocp &>/dev/null
cat > install-config.yaml <<EOF
---
apiVersion: v1
baseDomain: ${OC_NET_BASE_DOMAIN}
bootstrapInPlace:
  installationDisk: ${POD_NODE_INSTALL_DISK}
compute:
- architecture: ${POD_OC_ARCHITECTURE,,}
  hyperthreading: Enabled
  name: worker
  platform: {}
  replicas: 0
controlPlane:
  architecture: amd64
  hyperthreading: Enabled
  name: master
  platform: {}
  replicas: 1
metadata:
  creationTimestamp: null
  name: ${POD_NODE_ID}
networking: 
  clusterNetwork:
  - cidr: ${OC_CN_CIDR}
    hostPrefix: ${OC_CN_HOST_PREFIX}
  machineNetwork:
  - cidr: ${OC_MN_CIDR}
  networkType: ${OC_MN_TYPE}
  serviceNetwork:
  - ${OC_SN_CIDR}
platform:
  none: {}
publish: External
pullSecret: '${OC_PULL_SECRET}'
sshKey: '${OC_SSHKEY}'
EOF
RETVAL=$?
popd &>/dev/null
[[ ${RETVAL} -eq 0 ]] && success "- ok" || error "- fail"

doing "- Building OpenShift Single Node Ignition metadata"
pushd ~/ocp &>/dev/null
openshift-install create single-node-ignition-config &>/dev/null
RETVAL=$?
popd &>/dev/null
[[ ${RETVAL} -eq 0 ]] && success "- ok" || error "- fail"

doing "- Creating OpenShift Single Node Ignition manifests"
pushd ~/ocp &>/dev/null
openshift-install create manifests &>/dev/null
RETVAL=$?
popd &>/dev/null
[[ ${RETVAL} -eq 0 ]] && success "- ok" || error "- fail"

doing "- Adding SSH access to OpenShift node customizations"
pushd ~/ocp &>/dev/null
OC_CORE_USER=$(yq -r '.pod.openshift.defaults.username' ${SSE_CONFIG})
OC_SSHKEY=$(yq -r ".pod.openshift.defaults.sshKeys" ${SSE_CONFIG})
cat > 99-master-ssh.bu <<EOF
---
variant: openshift
version: ${BUTANE_VERSION}
metadata:
  labels:
    machineconfiguration.openshift.io/role: master
  name: 99-master-ssh
passwd:
  users:
    - name: ${OC_CORE_USER}
      ssh_authorized_keys:
        - ${OC_SSHKEY}
EOF
cat > 99-worker-ssh.bu <<EOF
---
variant: openshift
version: ${BUTANE_VERSION}
metadata:
  labels:
    machineconfiguration.openshift.io/role: worker
  name: 99-worker-ssh
passwd:
  users:
    - name: ${OC_CORE_USER}
      ssh_authorized_keys:
        - ${OC_SSHKEY}
EOF
butane -pr 99-master-ssh.bu -o openshift/99-ssh-master.yaml && \
butane -pr 99-worker-ssh.bu -o openshift/99-ssh-worker.yaml
RETVAL=$?
popd &>/dev/null
[[ ${RETVAL} -eq 0 ]] && success "- ok" || error "- fail"

doing "- Adding NTP OpenShift node customizations"
which butane &>/dev/null || install_butane
pushd ~/ocp &>/dev/null
cat > 99_master-chrony-conf-override.bu <<EOF
---
variant: openshift
version: ${BUTANE_VERSION}
metadata:
  name: 99_master-chrony-conf-override
  labels:
    machineconfiguration.openshift.io/role: master
storage:
  files:
  - path: /etc/chrony.conf
    mode: 0644 
    overwrite: true
    contents:
      inline: |
EOF
for NTP_HOST in $(yq -r ".externalServices.ntp[]" ${SSE_CONFIG}); do
  [[ "${NTP_HOST,,}" != "null" ]] && echo "        server ${NTP_HOST,,} iburst" >> ~/ocp/99_master-chrony-conf-override.bu
done
cat >> 99_master-chrony-conf-override.bu <<EOF
        driftfile /var/lib/chrony/drift
        makestep 1.0 3
        rtcsync
        logdir /var/log/chrony
        local stratum 3 orphan
EOF
butane -pr 99_master-chrony-conf-override.bu -o openshift/99_master-chrony-conf-override.yaml
RETVAL=$?
popd &>/dev/null
[[ ${RETVAL} -eq 0 ]] && success "- ok" || error "- fail"

doing "- Adding core password OpenShift node customizations"
OC_CORE_USER=$(yq -r '.pod.openshift.defaults.username' ${SSE_CONFIG})
OC_CORE_PASSWD=$(yq -r '.pod.openshift.defaults.password' ${SSE_CONFIG})
OC_HASH_PASSWD=$(openssl passwd -6 --noverify --stdin <<<"${OC_CORE_PASSWD}")
pushd ~/ocp &>/dev/null
cat > 99_passwd.bu <<EOF
---
variant: openshift
version: ${BUTANE_VERSION}
metadata:
  labels:
    machineconfiguration.openshift.io/role: master
  name: set-${OC_CORE_USER,,}-user-password
passwd:
  users:
    - name: ${OC_CORE_USER,,}
      password_hash: ${OC_HASH_PASSWD}
EOF
butane -pr 99_passwd.bu -o openshift/99_passwd.yaml
RETVAL=$?
popd &>/dev/null
[[ ${RETVAL} -eq 0 ]] && success "- ok" || error "- fail"

doing "- Producing NM Network Config"
POD_NODE_NIC="enp1s0"
POD_NODE_GW="169.60.49.1"
POD_NODE_NET="169.60.49.1"
POD_NODE_SUBNET_MASK="255.255.255.240"
POD_NODE_SUBNET_BITS="28"
DNS_NS_PRIMARY=$(yq -r ".dns.ns[0]" ${SSE_CONFIG})
BOOT_HOST_IPV4=$(getent ahostsv4 ${DNS_NS_PRIMARY}|head -1|awk '{print $1'})
POD_NODE_NIC_UUID=$(uuid -v 4)
MGMT_BASE_DOMAIN=$(yq -r ".networks.baseDomain" ${SSE_CONFIG})
DNS_NS_PRIMARY=$(yq -r ".dns.ns[0]" ${SSE_CONFIG})
# only way to set hostname either via DHCP at install or hardcode via dracut kernel argument
KERNEL_ARGS="ip=${POD_NODE_IP}::${POD_NODE_NET}:${POD_NODE_SUBNET_MASK}:${POD_NODE_ID,,}.${MGMT_BASE_DOMAIN,,}:${POD_NODE_NIC}:on:${POD_NODE_GW} nameserver=${BOOT_HOST_IPV4}"
pushd ~/ocp &>/dev/null
cat > ${POD_NODE_NIC,,}.nmconnection <<EOF
[connection]
autoconnect=true
autoconnect-slaves=-1
id=${POD_NODE_NIC,,}
interface-name=${POD_NODE_NIC,,}
type=802-3-ethernet
uuid=${POD_NODE_NIC_UUID}
autoconnect-priority=1

[ipv4]
address0=${POD_NODE_IP}/${POD_NODE_SUBNET_BITS}
dhcp-timeout=2147483647
dns=${BOOT_HOST_IPV4}
dns-priority=40
method=manual
route0=0.0.0.0/0,${POD_NODE_GW},0
route0_options=table=254

[ipv6]
dhcp-timeout=2147483647
method=disabled
EOF
RETVAL=$?
popd &>/dev/null
[[ ${RETVAL} -eq 0 ]] && success "- ok" || error "- fail"

doing "- Building OpenShift RHCOS ISO"
pushd ~/ocp &>/dev/null
coreos-installer iso ignition embed \
         --ignition-file bootstrap-in-place-for-live-iso.ign \
         --force \
         -o ${RHCOS_FILE} \
         /var/www/html/iso/${RHCOS_FILE} &>/dev/null
RETVAL=$?
popd &>/dev/null
[[ ${RETVAL} -eq 0 ]] && success "- ok" || error "- fail"

doing "- Customizing OpenShift RHCOS ISO"
POD_NODE_INSTALL_DISK=$(yq -r ".pod.openshift.installationDisk" ${SSE_CONFIG})
pushd ~/ocp &>/dev/null
[[ -f "/var/www/html/iso/${POD_NODE_ID,,}.iso" ]] && rm -f /var/www/html/iso/${POD_NODE_ID,,}.iso &>/dev/null
coreos-installer iso customize \
         --dest-ignition bootstrap-in-place-for-live-iso.ign \
         --dest-device ${POD_NODE_INSTALL_DISK} \
         --dest-console tty0 \
         --dest-console ttyS0 \
         --network-keyfile ${POD_NODE_NIC,,}.nmconnection \
         --dest-karg-append "${KERNEL_ARGS}" \
        --force \
         ${RHCOS_FILE} \
         -o /var/www/html/iso/${POD_NODE_ID,,}.iso &>/dev/null && \
chmod 644 /var/www/html/iso/${POD_NODE_ID,,}.iso
RETVAL=$?
[[ ${RETVAL} -eq 0 ]] && success "- ok" || error "- fail"

# grab kubeadmin secret
pushd ~/ocp &>/dev/null
K8S_USER="kubeadmin"
K8S_PASSWD=$(cat auth/${K8S_USER}-password)
cp -f auth/${K8S_USER}-password ${HOME}/${POD_NODE_ID}-${K8S_USER}-password &>/dev/null
popd &>/dev/null

# grab kubeconfig
pushd ~/ocp &>/dev/null
cp -f auth/kubeconfig $HOME/${POD_NODE_ID}-kubeconfig &>/dev/null
popd &>/dev/null

doing "- Updating node records"
add_node "${POD_NODE_ID}" "${POD_NODE_IP}" "${K8S_USER}" "${K8S_PASSWD}"
RETVAL=$?
[[ ${RETVAL} -eq 0 ]] && success "- ok" || error "- fail"

doing "- Updating DNS Server zones"
build_dns_server_zones
RETVAL=$?
[[ ${RETVAL} -eq 0 ]] && success "- ok" || error "- fail"

doing "- Checking DNS update"
DNS_NODE_REC=$(dig +noall +answer @${DNS_NS_PRIMARY} api.${POD_NODE_ID,,}.${MGMT_BASE_DOMAIN} api-int.${POD_NODE_ID,,}.${MGMT_BASE_DOMAIN} *.apps.${POD_NODE_ID,,}.${MGMT_BASE_DOMAIN}|wc -l)
[[ ${DNS_NODE_REC} -ge 3 ]] && RETVAL=0 || RETVAL=1
[[ ${RETVAL} -eq 0 ]] && success "- ok" || error "- fail"

# wait for pod node bootstrap
doing "- Waiting for Pod Node bootstrap"
pusshd ~/ocp &>/dev/null
openshift-install wait-for bootstrap-complete
RETVAL=$?
[[ ${RETVAL} -eq 0 ]] && success "- ok" || error "- fail"

# wait for pod node
doing "- Waiting for Pod Node install-complete"
pushd ~/ocp &>/dev/null
openshift-install wait-for install-complete
RETVAL=$?
if [ ${RETVAL} -eq 0 ] ; then
  export KUBECONFIG=auth/kubeconfig
  oc get nodes
  RETVAL=$?
fi
popd &>/dev/null &>/dev/null
[[ -d ~/ocp ]] && rm -R -f ~/ocp &>/dev/null
[[ ${RETVAL} -eq 0 ]] && success "- ok" || error "- fail"

# apparently need to also install LVM-Operator for storage
# https://github.com/openshift/lvm-operator

# tidy
clean_tmp_files

[[ ${RETVAL} -eq 0 ]] && success "- completed" || error "- fail"

exit ${RETVAL}
