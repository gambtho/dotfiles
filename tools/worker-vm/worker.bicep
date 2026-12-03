targetScope = 'resourceGroup'

metadata description = 'One named Azure worker that references an existing VNet/subnet/NAT path.'

@description('Azure region. Defaults to the resource group region.')
param location string = resourceGroup().location

@description('Name used for the VM and its supporting resources.')
param vmName string

@allowed([
  'general'
  'heavy'
])
@description('Worker workload profile represented in cloud-init and tags.')
param profile string

@allowed([
  'Standard_D16as_v5'
])
@description('Azure VM size. The heavy memory slice is valid for the approved 64-GiB class.')
param vmSize string = 'Standard_D16as_v5'

@allowed([
  ''
  'Standard_D8as_v5'
])
@description('Optional 32-GiB size override for the general profile only.')
param generalVmSize string = ''

@minValue(32)
@description('OS disk size in GiB.')
param osDiskSizeGB int = 256

@allowed([
  'Premium_LRS'
  'StandardSSD_LRS'
])
@description('Managed OS disk storage SKU.')
param osDiskSku string = 'Premium_LRS'

@description('Exact Canonical Ubuntu 24.04 image version; latest is rejected.')
param ubuntuImageVersion string

@description('Local administrator account created by Azure.')
param adminUsername string

@description('One OpenSSH public key for the administrator account. Never pass its private half.')
param adminSshPublicKey string

@description('Rendered, secret-free cloud-init text.')
param cloudInit string

@description('Existing VNet resource ID, retained in the deployment output for operator verification.')
param vnetId string

@description('Existing subnet resource ID used by the worker NIC.')
param subnetId string

@description('Existing NAT Gateway resource ID, retained in the deployment output for operator verification.')
param natGatewayId string

var selectedVmSize = empty(generalVmSize) ? vmSize : (profile == 'general' ? generalVmSize : fail('generalVmSize is not supported by the heavy profile'))
var nsgName = '${vmName}-nsg'
var nicName = '${vmName}-nic'
var vnetIdParts = split(vnetId, '/')
var subnetIdParts = split(subnetId, '/')
var pinnedUbuntuImageVersion = toLower(ubuntuImageVersion) == 'latest' ? fail('ubuntuImageVersion must be an exact version, not latest') : ubuntuImageVersion
var validatedCloudInit = contains(cloudInit, 'profile=${profile};') && contains(cloudInit, 'user="${adminUsername}"') && !contains(cloudInit, '@WORKER_PROFILE@') && !contains(cloudInit, '@ADMIN_USERNAME@') && !contains(cloudInit, '@DOTFILES_REVISION@')
  ? cloudInit
  : fail('cloudInit must be rendered for the selected worker profile')

resource existingSubnet 'Microsoft.Network/virtualNetworks/subnets@2024-05-01' existing = {
  name: '${vnetIdParts[8]}/${subnetIdParts[10]}'
  scope: resourceGroup(vnetIdParts[2], vnetIdParts[4])
}

var validatedSubnetId = toLower(existingSubnet.id) == toLower(subnetId) && toLower(existingSubnet.properties.natGateway.id) == toLower(natGatewayId)
  ? subnetId
  : fail('subnetId must belong to vnetId and use natGatewayId')

resource nsg 'Microsoft.Network/networkSecurityGroups@2024-05-01' = {
  name: nsgName
  location: location
  properties: {
    securityRules: [
      {
        name: 'DenyAllInbound'
        properties: {
          description: 'No inbound path. Tailscale and relays establish outbound connections.'
          priority: 100
          direction: 'Inbound'
          access: 'Deny'
          protocol: '*'
          sourceAddressPrefix: '*'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '*'
        }
      }
    ]
  }
}

resource nic 'Microsoft.Network/networkInterfaces@2024-05-01' = {
  name: nicName
  location: location
  properties: {
    networkSecurityGroup: {
      id: nsg.id
    }
    ipConfigurations: [
      {
        name: 'ipconfig1'
        properties: {
          privateIPAllocationMethod: 'Dynamic'
          subnet: {
            id: validatedSubnetId
          }
        }
      }
    ]
  }
}

resource vm 'Microsoft.Compute/virtualMachines@2024-07-01' = {
  name: vmName
  location: location
  identity: {
    type: 'SystemAssigned'
  }
  tags: {
    workerProfile: profile
    managedBy: 'worker-vm-template'
  }
  properties: {
    hardwareProfile: {
      vmSize: selectedVmSize
    }
    securityProfile: {
      securityType: 'TrustedLaunch'
      uefiSettings: {
        secureBootEnabled: true
        vTpmEnabled: true
      }
    }
    storageProfile: {
      imageReference: {
        publisher: 'Canonical'
        offer: 'ubuntu-24_04-lts'
        sku: 'server'
        version: pinnedUbuntuImageVersion
      }
      osDisk: {
        name: '${vmName}-os'
        createOption: 'FromImage'
        diskSizeGB: osDiskSizeGB
        managedDisk: {
          storageAccountType: osDiskSku
        }
        deleteOption: 'Delete'
      }
    }
    osProfile: {
      computerName: vmName
      adminUsername: adminUsername
      customData: base64(validatedCloudInit)
      linuxConfiguration: {
        disablePasswordAuthentication: true
        ssh: {
          publicKeys: [
            {
              path: '/home/${adminUsername}/.ssh/authorized_keys'
              keyData: adminSshPublicKey
            }
          ]
        }
        patchSettings: {
          patchMode: 'ImageDefault'
        }
      }
    }
    networkProfile: {
      networkInterfaces: [
        {
          id: nic.id
          properties: {
            deleteOption: 'Delete'
          }
        }
      ]
    }
    diagnosticsProfile: {
      bootDiagnostics: {
        enabled: true
      }
    }
  }
}

output vmId string = vm.id
output privateIp string = nic.properties.ipConfigurations[0].properties.privateIPAddress
output vnetId string = vnetId
output subnetId string = subnetId
output natGatewayId string = natGatewayId
