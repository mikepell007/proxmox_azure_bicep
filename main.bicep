// =====================
// Parameters
// =====================
@description('Base name used to derive resource names')
param baseName string = 'ludus-host'

@description('Number of identical VMs to create')
param vmCount int = 3

@description('Virtual Machine size - must support nested virtualization')
param vmSize string = 'Standard_D4s_v5'

@description('Virtual Machine for NFS Server')
param nfsVMSize string = 'Standard_D4as_v6'

@description('Virtual machine size for app server')
param appVMSize string = 'Standard_D4as_v6'

@description('Azure region for all resources')
param location string = resourceGroup().location

@description('Virtual network name')
param vnetName string = 'vnetc-ludus-eastus2'

@description('Subnet name inside the VNet')
param subnetName string = 'snetc-ludus-1'

@description('Shutdown notification email address')
param shutdownNotifyEmail string = 'admin@example.com'

@description('Source addresses/CIDRs we allow secure traffic from')
param allowFromSourceAddressPrefixes array = []

@description('Source addresses/CIDRs we allow Ludus API from')
param allowedLudusAPIAddressPrefixes array = []

@description('Admin username for the VM')
param adminUsername string = 'ludusadmin'

@secure()
@description('Admin password for the VM')
param adminPassword string

@description('Mount point for the data disk')
param mountPoint string = '/mnt/data'

@description('Name for the NFS server VM')
param nfsServerName string = 'ludus-nfs'

@description('Name for the application server VM')
param appServerName string = 'ludus-app'

// =====================
// Variables
// =====================

var nfsCloudInit = '''#cloud-config
package_update: true
package_upgrade: false
packages:
  - parted
  - util-linux
  - e2fsprogs
  - nfs-kernel-server
write_files:
  - path: /usr/local/sbin/mount-data-disk.sh
    permissions: '0755'
    owner: root:root
    content: |
      #!/usr/bin/env bash
      set -euo pipefail
      MOUNT_POINT="/srv/nfs"
      LUN="0"
      CANDIDATES=("/dev/disk/azure/data/by-lun/${LUN}" "/dev/disk/azure/scsi1/lun${LUN}")
      DISK=""
      for p in "${CANDIDATES[@]}"; do [ -b "${p}" ] && DISK="${p}" && break; done
      if [ -z "${DISK}" ]; then exit 1; fi
      PART="${DISK}-part1"
      if [ ! -b "${PART}" ]; then
        parted -s "${DISK}" mklabel gpt mkpart primary 0% 100%
        udevadm settle
        mkfs.ext4 -F "${PART}"
      fi
      mkdir -p "${MOUNT_POINT}"
      UUID=$(blkid -s UUID -o value "${PART}")
      grep -q "${UUID}" /etc/fstab || echo "UUID=${UUID} ${MOUNT_POINT} ext4 defaults,nofail 0 2" >> /etc/fstab
      mount -a
runcmd:
  - [ bash, -lc, "/usr/local/sbin/mount-data-disk.sh" ]
  - [ bash, -lc, "mkdir -p /srv/nfs/export && echo '/srv/nfs *(rw,sync,no_subtree_check,no_root_squash)' > /etc/exports && exportfs -ra && systemctl enable nfs-kernel-server && systemctl restart nfs-kernel-server" ]
'''

var cloudInit = replace(replace(replace('''#cloud-config
package_update: true
package_upgrade: false
packages:
  - parted
  - util-linux
  - e2fsprogs
  - git
write_files:
  - path: /usr/local/sbin/mount-data-disk.sh
    permissions: '0755'
    owner: root:root
    content: |
      #!/usr/bin/env bash
      set -euo pipefail
      MOUNT_POINT="__MOUNT_POINT__"
      LUN="0"
      CANDIDATES=("/dev/disk/azure/data/by-lun/${LUN}" "/dev/disk/azure/scsi1/lun${LUN}")
      DISK=""
      for p in "${CANDIDATES[@]}"; do [ -b "${p}" ] && DISK="${p}" && break; done
      if [ -z "${DISK}" ]; then exit 1; fi
      PART="${DISK}-part1"
      if [ ! -b "${PART}" ]; then
        parted -s "${DISK}" mklabel gpt mkpart primary 0% 100%
        udevadm settle
        mkfs.ext4 -F "${PART}"
      fi
      mkdir -p "${MOUNT_POINT}"
      UUID=$(blkid -s UUID -o value "${PART}")
      grep -q "${UUID}" /etc/fstab || echo "UUID=${UUID} ${MOUNT_POINT} ext4 defaults,nofail 0 2" >> /etc/fstab
      mount -a
runcmd:
  - [ bash, -lc, "/usr/local/sbin/mount-data-disk.sh" ]
''', '__MOUNT_POINT__', mountPoint), '\r\n', '\n'), '\r', '\n')

// =====================
// Network: VNet & Subnet
// =====================

resource vnet 'Microsoft.Network/virtualNetworks@2024-05-01' = {
  name: vnetName
  location: location
  properties: {
    addressSpace: {
      addressPrefixes: [ '10.0.0.0/16' ]
    }
    subnets: [
      {
        name: subnetName
        properties: {
          addressPrefix: '10.0.1.0/24'
        }
      }
    ]
  }
}

// =====================
// Network: NSG
// =====================

resource nsg 'Microsoft.Network/networkSecurityGroups@2024-05-01' = {
  name: '${baseName}-nsg'
  location: location
  properties: {
    securityRules: [
      {
        name: 'ssh-from-jump'
        properties: {
          priority: 100
          protocol: 'Tcp'
          access: 'Allow'
          direction: 'Inbound'
          sourcePortRange: '*'
          destinationPortRange: '22'
          sourceAddressPrefixes: !empty(allowFromSourceAddressPrefixes) ? allowFromSourceAddressPrefixes : ['*']
          destinationAddressPrefix: '*'
        }
      }
      {
        name: 'ludus-api'
        properties: {
          priority: 105
          protocol: 'Tcp'
          access: 'Allow'
          direction: 'Inbound'
          sourcePortRange: '*'
          destinationPortRange: '8080'
          sourceAddressPrefixes: !empty(allowedLudusAPIAddressPrefixes) ? allowedLudusAPIAddressPrefixes : ['*']
          destinationAddressPrefix: '*'
        }
      }
    ]
  }
}

// =====================
// Iterated Resources (IPs, NICs, VMs)
// =====================

resource publicIPs 'Microsoft.Network/publicIPAddresses@2024-05-01' = [for i in range(0, vmCount): {
  name: '${baseName}-ip-${i}'
  location: location
  sku: { name: 'Standard' }
  properties: {
    publicIPAllocationMethod: 'Static'
    dnsSettings: {
      domainNameLabel: toLower('${baseName}-${i}-${uniqueString(resourceGroup().id)}')
    }
  }
}]

resource nics 'Microsoft.Network/networkInterfaces@2024-05-01' = [for i in range(0, vmCount): {
  name: '${baseName}-nic-${i}'
  location: location
  properties: {
    networkSecurityGroup: { id: nsg.id }
    ipConfigurations: [
      {
        name: 'ipconfig1'
        properties: {
          publicIPAddress: { id: publicIPs[i].id }
          subnet: { id: vnet.properties.subnets[0].id }
        }
      }
    ]
  }
}]

resource vms 'Microsoft.Compute/virtualMachines@2024-07-01' = [for i in range(0, vmCount): {
  name: '${baseName}-${i}'
  location: location
  properties: {
    hardwareProfile: { vmSize: vmSize }
    storageProfile: {
      imageReference: {
        publisher: 'debian'
        offer: 'debian-13'
        sku: '13-gen2'
        version: 'latest'
      }
      osDisk: {
        createOption: 'FromImage'
        managedDisk: { storageAccountType: 'Premium_LRS' }
      }
      dataDisks: [
        {
          lun: 0
          name: '${baseName}-datadisk-${i}'
          createOption: 'Empty'
          diskSizeGB: 1024
          managedDisk: { storageAccountType: 'Premium_LRS' }
        }
      ]
    }
    networkProfile: {
      networkInterfaces: [ { id: nics[i].id } ]
    }
    osProfile: {
      computerName: '${baseName}-${i}'
      adminUsername: adminUsername
      adminPassword: adminPassword
      customData: base64(cloudInit)
    }
  }
}]

resource shutdownSchedules 'Microsoft.DevTestLab/schedules@2018-09-15' = [for i in range(0, vmCount): {
  name: 'shutdown-computevm-${baseName}-${i}'
  location: location
  properties: {
    status: 'Enabled'
    taskType: 'ComputeVmShutdownTask'
    dailyRecurrence: {
      time: '2300' // 11:00 PM
    }
    timeZoneId: 'Eastern Standard Time'
    targetResourceId: vms[i].id
    notificationSettings: {
      status: 'Enabled'
      timeInMinutes: 30 // Added this to satisfy the "NumberNotInRange" error
      emailRecipient: shutdownNotifyEmail
    }
  }
}]

// =====================
// NFS Server
// =====================

resource nfsPublicIP 'Microsoft.Network/publicIPAddresses@2024-05-01' = {
  name: '${nfsServerName}-ip'
  location: location
  sku: { name: 'Standard' }
  properties: {
    publicIPAllocationMethod: 'Static'
    dnsSettings: {
      domainNameLabel: toLower('${nfsServerName}-${uniqueString(resourceGroup().id)}')
    }
  }
}

resource nfsNic 'Microsoft.Network/networkInterfaces@2024-05-01' = {
  name: '${nfsServerName}-nic'
  location: location
  properties: {
    networkSecurityGroup: { id: nsg.id }
    ipConfigurations: [
      {
        name: 'ipconfig1'
        properties: {
          publicIPAddress: { id: nfsPublicIP.id }
          subnet: { id: vnet.properties.subnets[0].id }
        }
      }
    ]
  }
}

resource nfsVm 'Microsoft.Compute/virtualMachines@2024-07-01' = {
  name: nfsServerName
  location: location
  properties: {
    hardwareProfile: { vmSize: nfsVMSize }
    storageProfile: {
      imageReference: {
        publisher: 'debian'
        offer: 'debian-13'
        sku: '13-gen2'
        version: 'latest'
      }
      osDisk: {
        createOption: 'FromImage'
        managedDisk: { storageAccountType: 'Premium_LRS' }
      }
      dataDisks: [
        {
          lun: 0
          name: '${nfsServerName}-datadisk'
          createOption: 'Empty'
          diskSizeGB: 1024
          managedDisk: { storageAccountType: 'Premium_LRS' }
        }
      ]
    }
    networkProfile: {
      networkInterfaces: [ { id: nfsNic.id } ]
    }
    osProfile: {
      computerName: nfsServerName
      adminUsername: adminUsername
      adminPassword: adminPassword
      customData: base64(nfsCloudInit)
    }
  }
}

resource nfsShutdownSchedule 'Microsoft.DevTestLab/schedules@2018-09-15' = {
  name: 'shutdown-computevm-${nfsServerName}'
  location: location
  properties: {
    status: 'Enabled'
    taskType: 'ComputeVmShutdownTask'
    dailyRecurrence: { time: '2300' }
    timeZoneId: 'Eastern Standard Time'
    targetResourceId: nfsVm.id
    notificationSettings: {
      status: 'Enabled'
      timeInMinutes: 30
      emailRecipient: shutdownNotifyEmail
    }
  }
}

// =====================
// App Server
// =====================

resource appNsg 'Microsoft.Network/networkSecurityGroups@2024-05-01' = {
  name: '${appServerName}-nsg'
  location: location
  properties: {
    securityRules: [
      {
        name: 'ssh'
        properties: {
          priority: 100
          protocol: 'Tcp'
          access: 'Allow'
          direction: 'Inbound'
          sourcePortRange: '*'
          destinationPortRange: '22'
          sourceAddressPrefixes: !empty(allowFromSourceAddressPrefixes) ? allowFromSourceAddressPrefixes : ['*']
          destinationAddressPrefix: '*'
        }
      }
      {
        name: 'http'
        properties: {
          priority: 200
          protocol: 'Tcp'
          access: 'Allow'
          direction: 'Inbound'
          sourcePortRange: '*'
          destinationPortRange: '80'
          sourceAddressPrefix: '*'
          destinationAddressPrefix: '*'
        }
      }
      {
        name: 'https'
        properties: {
          priority: 201
          protocol: 'Tcp'
          access: 'Allow'
          direction: 'Inbound'
          sourcePortRange: '*'
          destinationPortRange: '443'
          sourceAddressPrefix: '*'
          destinationAddressPrefix: '*'
        }
      }
    ]
  }
}

resource appPublicIP 'Microsoft.Network/publicIPAddresses@2024-05-01' = {
  name: '${appServerName}-ip'
  location: location
  sku: { name: 'Standard' }
  properties: {
    publicIPAllocationMethod: 'Static'
    dnsSettings: {
      domainNameLabel: toLower('${appServerName}-${uniqueString(resourceGroup().id)}')
    }
  }
}

resource appNic 'Microsoft.Network/networkInterfaces@2024-05-01' = {
  name: '${appServerName}-nic'
  location: location
  properties: {
    networkSecurityGroup: { id: appNsg.id }
    ipConfigurations: [
      {
        name: 'ipconfig1'
        properties: {
          publicIPAddress: { id: appPublicIP.id }
          subnet: { id: vnet.properties.subnets[0].id }
        }
      }
    ]
  }
}

resource appVm 'Microsoft.Compute/virtualMachines@2024-07-01' = {
  name: appServerName
  location: location
  properties: {
    hardwareProfile: { vmSize: appVMSize }
    storageProfile: {
      imageReference: {
        publisher: 'debian'
        offer: 'debian-13'
        sku: '13-gen2'
        version: 'latest'
      }
      osDisk: {
        createOption: 'FromImage'
        managedDisk: { storageAccountType: 'Premium_LRS' }
      }
    }
    networkProfile: {
      networkInterfaces: [ { id: appNic.id } ]
    }
    osProfile: {
      computerName: appServerName
      adminUsername: adminUsername
      adminPassword: adminPassword
    }
  }
}

resource appShutdownSchedule 'Microsoft.DevTestLab/schedules@2018-09-15' = {
  name: 'shutdown-computevm-${appServerName}'
  location: location
  properties: {
    status: 'Enabled'
    taskType: 'ComputeVmShutdownTask'
    dailyRecurrence: { time: '2300' }
    timeZoneId: 'Eastern Standard Time'
    targetResourceId: appVm.id
    notificationSettings: {
      status: 'Enabled'
      timeInMinutes: 30
      emailRecipient: shutdownNotifyEmail
    }
  }
}
