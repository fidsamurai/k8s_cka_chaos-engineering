#!/bin/bash

set -euo pipefail

countCplane=$1
countWorker=$2
sshKeyCplane=$3
sshKeyWorker=$4

#Script run validation
if (( $countCplane < 1 || $countCplane > 3 || $countWorker < 1 || $countWorker > 3 )); then
  echo "run script with ./cloudInitWrapper.sh <number of cplanes (min 1 and max 3)> <number of workers (min 1 and max 3)> <pubkey Cplane> <pubkey Worker>"
  exit 2
elif [[ -z $sshKeyCplane || -z $sshKeyWorker ]]; then
  echo "run script with ./cloudInitWrapper.sh <number of cplanes (min 1 and max 3)> <number of workers (min 1 and max 3)> <pubkey Cplane> <pubkey Worker>"
  exit 2
else
  echo "Starting setup with Cplane count of: ${countCplane} and Worker count of: ${countWorker}"
fi

#Cplane setup
for ((i = 1; i <= countCplane; i++)); do
  #Check whether already created previously
  diskPath="/var/lib/libvirt/fid-k8s/ubuntu-24-04-base.img"
  cloudInitPath="/var/lib/libvirt/fid-k8s/cloudInit/cplane-${i}"
  cloudInitCheck=$(ls -l /var/lib/libvirt/fid-k8s/cloudInit/cplane-${i} | wc -l)
  if (( $cloudInitCheck == 0 )); then
    #Create the cloudInitConfigs in specific 
    echo "Creating cloud-init configs in $cloudInitPath"
    sudo mkdir -p $cloudInitPath
    sudo tee "$cloudInitPath/user-data" > /dev/null << EOF 
#cloud-config
hostname: cplane-${i}
manage_etc_hosts: true

users:
  - name: ubuntu
    groups: sudo
    shell: /bin/bash
    sudo: ALL=(ALL) NOPASSWD:ALL
    lock_passwd: true
    ssh_authorized_keys:
      - $sshKeyCplane

write_files:
  - path: /etc/modules-load.d/k8s.conf
    content: |
      overlay
      br_netfilter
  - path: /etc/sysctl.d/k8s.conf
    content: |
      net.bridge.bridge-nf-call-iptables  = 1
      net.bridge.bridge-nf-call-ip6tables = 1
      net.ipv4.ip_forward                 = 1
  - path: /usr/local/bin/k8s-bootstrap.sh
    permissions: '0755'
    content: |
      #!/usr/bin/env bash
      set -euo pipefail
      export DEBIAN_FRONTEND=noninteractive

      # 1. Disable swap and load kernel settings
      swapoff -a
      sed -i '/ swap / s/^\(.*\)$/#\1/g' /etc/fstab
      modprobe overlay
      modprobe br_netfilter
      sysctl --system

      # 2. Install containerd.io from Docker APT repo
      apt-get update
      apt-get install -y ca-certificates curl gnupg
      install -m 0755 -d /etc/apt/keyrings

      curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
        | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
      chmod a+r /etc/apt/keyrings/docker.gpg

      echo "deb [arch=\$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
      https://download.docker.com/linux/ubuntu \$(. /etc/os-release && echo "\$VERSION_CODENAME") stable" \
        > /etc/apt/sources.list.d/docker.list

      apt-get update
      apt-get install -y containerd.io

      mkdir -p /etc/containerd
      containerd config default > /etc/containerd/config.toml
      sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
      systemctl enable --now containerd

      # 3. Install and pin Kubernetes v1.37 (change to v1.36 if drilling upgrade first)
      K8S_MINOR="v1.37"
      curl -fsSL "https://pkgs.k8s.io/core:/stable:/\${K8S_MINOR}/deb/Release.key" \
        | gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
      chmod 644 /etc/apt/keyrings/kubernetes-apt-keyring.gpg

      echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] \
      https://pkgs.k8s.io/core:/stable:/\${K8S_MINOR}/deb/ /" \
        > /etc/apt/sources.list.d/kubernetes.list
      chmod 644 /etc/apt/sources.list.d/kubernetes.list

      apt-get update
      apt-get install -y kubelet kubeadm kubectl
      apt-mark hold kubelet kubeadm kubectl
      systemctl enable --now kubelet

runcmd:
  - /usr/local/bin/k8s-bootstrap.sh
EOF
    echo "user-data script for cplane-${i} completed"

    sudo tee $cloudInitPath/network-config > /dev/null << EOF
  version: 2
  ethernets:
    nic0:
      match:
        name: "en*"
      dhcp4: false
      addresses:
        - 192.168.122.1${i}/24
      routes:
        - to: default
          via: 192.168.122.1
      nameservers:
        addresses:
          - 192.168.122.1
          - 1.1.1.1
EOF
    echo "network-config script for cplane-${i} completed"

    sudo tee "$cloudInitPath/meta-data" > /dev/null << EOF
instance-id: cplane-${i}
local-hostname: cplane-${i}
EOF
    echo "meta-data script for cplane-${i} completed"

    #Virt-install the VM
    sudo qemu-img create -f qcow2 -F qcow2 \
      -b $diskPath \
      /var/lib/libvirt/fid-k8s/cloudInit/cplane-${i}.qcow2 10G
    echo "Starting with cplane-${i} setup"
    sudo virt-install -n cplane-${i} --osinfo ubuntu24.04 \
      --memory 2048 --vcpus 2\
      --disk path=/var/lib/libvirt/fid-k8s/cloudInit/cplane-${i}.qcow2,format=qcow2 \
      -w network=default,model=virtio \
      --cloud-init user-data=$cloudInitPath/user-data,meta-data=$cloudInitPath/meta-data,network-config=$cloudInitPath/network-config \
      --import \
      --noautoconsole
    echo "Completed VM setup cplane-${i}"
  else
    echo "The configuration already exists, continuing"
    continue;
  fi
done

#Worker setup
for ((i = 1; i <= countWorker; i++)); do
  #Check whether already created previously
  diskPath="/var/lib/libvirt/fid-k8s/ubuntu-24-04-base.img"
  cloudInitPath="/var/lib/libvirt/fid-k8s/cloudInit/worker-${i}"
  cloudInitCheck=$(ls -l /var/lib/libvirt/fid-k8s/cloudInit/worker-${i} | wc -l)
  if (( $cloudInitCheck == 0 )); then
    #Create the cloudInitConfigs in specific 
    echo "Creating cloud-init configs in $cloudInitPath"
    sudo mkdir -p $cloudInitPath
    sudo tee "$cloudInitPath/user-data" > /dev/null << EOF
#cloud-config
hostname: worker-${i}
manage_etc_hosts: true

users:
  - name: ubuntu
    groups: sudo
    shell: /bin/bash
    sudo: ALL=(ALL) NOPASSWD:ALL
    lock_passwd: true
    ssh_authorized_keys:
      - $sshKeyWorker

write_files:
  - path: /etc/modules-load.d/k8s.conf
    content: |
      overlay
      br_netfilter
  - path: /etc/sysctl.d/k8s.conf
    content: |
      net.bridge.bridge-nf-call-iptables  = 1
      net.bridge.bridge-nf-call-ip6tables = 1
      net.ipv4.ip_forward                 = 1
  - path: /usr/local/bin/k8s-bootstrap.sh
    permissions: '0755'
    content: |
      #!/usr/bin/env bash
      set -euo pipefail
      export DEBIAN_FRONTEND=noninteractive

      # 1. Disable swap and load kernel settings
      swapoff -a
      sed -i '/ swap / s/^\(.*\)$/#\1/g' /etc/fstab
      modprobe overlay
      modprobe br_netfilter
      sysctl --system

      # 2. Install containerd.io from Docker APT repo
      apt-get update
      apt-get install -y ca-certificates curl gnupg
      install -m 0755 -d /etc/apt/keyrings

      curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
        | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
      chmod a+r /etc/apt/keyrings/docker.gpg

      echo "deb [arch=\$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
      https://download.docker.com/linux/ubuntu \$(. /etc/os-release && echo "\$VERSION_CODENAME") stable" \
        > /etc/apt/sources.list.d/docker.list

      apt-get update
      apt-get install -y containerd.io

      mkdir -p /etc/containerd
      containerd config default > /etc/containerd/config.toml
      sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
      systemctl enable --now containerd

      # 3. Install and pin Kubernetes v1.37 (change to v1.36 if drilling upgrade first)
      K8S_MINOR="v1.37"
      curl -fsSL "https://pkgs.k8s.io/core:/stable:/\${K8S_MINOR}/deb/Release.key" \
        | gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
      chmod 644 /etc/apt/keyrings/kubernetes-apt-keyring.gpg

      echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] \
      https://pkgs.k8s.io/core:/stable:/\${K8S_MINOR}/deb/ /" \
        > /etc/apt/sources.list.d/kubernetes.list
      chmod 644 /etc/apt/sources.list.d/kubernetes.list

      apt-get update
      apt-get install -y kubelet kubeadm kubectl
      apt-mark hold kubelet kubeadm kubectl
      systemctl enable --now kubelet

runcmd:
  - /usr/local/bin/k8s-bootstrap.sh
EOF
    echo "user-data script for worker-${i} completed"

    sudo tee $cloudInitPath/network-config > /dev/null << EOF
  version: 2
  ethernets:
    nic0:
      match:
        name: "en*"
      dhcp4: false
      addresses:
        - 192.168.122.2${i}/24
      routes:
        - to: default
          via: 192.168.122.1
      nameservers:
        addresses:
          - 192.168.122.1
          - 1.1.1.1
EOF
    echo "network-config script for worker-${i} completed"

    sudo tee "$cloudInitPath/meta-data" > /dev/null << EOF
instance-id: worker-${i}
local-hostname: worker-${i}
EOF
    echo "meta-data script for worker-${i} completed"

    #Virt-install the VM
    sudo qemu-img create -f qcow2 -F qcow2 \
      -b $diskPath \
      /var/lib/libvirt/fid-k8s/cloudInit/worker-${i}.qcow2 10G
    echo "Starting with worker-${i} setup"
    sudo virt-install -n worker-${i} --osinfo ubuntu24.04 \
      --memory 2048 --vcpus 2\
      --disk path=/var/lib/libvirt/fid-k8s/cloudInit/worker-${i}.qcow2,format=qcow2 \
      -w network=default,model=virtio \
      --cloud-init user-data=$cloudInitPath/user-data,meta-data=$cloudInitPath/meta-data,network-config=$cloudInitPath/network-config \
      --import \
      --noautoconsole
    echo "Completed VM setup worker-${i}"
  else
    echo "The configuration already exists, continuing"
    continue;
  fi
done