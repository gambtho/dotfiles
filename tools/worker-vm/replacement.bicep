targetScope = 'resourceGroup'

metadata description = 'Create a dedicated NAT network and one general D8 worker in the same resource group.'

param location string = resourceGroup().location
param vnetName string = 'worker-fleet-vnet'
param subnetName string = 'workers'
param addressPrefix string
param subnetAddressPrefix string
param vmName string
param ubuntuImageVersion string
param adminUsername string
param adminSshPublicKey string
param cloudInit string

module network './network.bicep' = {
  name: 'worker-network'
  params: {
    location: location
    vnetName: vnetName
    subnetName: subnetName
    addressPrefix: addressPrefix
    subnetAddressPrefix: subnetAddressPrefix
  }
}

module worker './worker.bicep' = {
  name: 'replacement-worker'
  params: {
    location: location
    vmName: vmName
    profile: 'general'
    generalVmSize: 'Standard_D8as_v5'
    osDiskSizeGB: 128
    osDiskSku: 'Premium_LRS'
    ubuntuImageVersion: ubuntuImageVersion
    adminUsername: adminUsername
    adminSshPublicKey: adminSshPublicKey
    cloudInit: cloudInit
    vnetId: resourceId('Microsoft.Network/virtualNetworks', vnetName)
    subnetId: resourceId('Microsoft.Network/virtualNetworks/subnets', vnetName, subnetName)
    natGatewayId: resourceId('Microsoft.Network/natGateways', '${vnetName}-nat')
  }
  dependsOn: [network]
}

output vmId string = worker.outputs.vmId
output subnetId string = network.outputs.subnetId
output publicIpId string = network.outputs.publicIpId
