targetScope = 'resourceGroup'

metadata description = 'One shared VNet, subnet, NSG, static public IP, and NAT Gateway for named workers.'

@description('Azure region. Defaults to the resource group region.')
param location string = resourceGroup().location

@description('Virtual network name.')
param vnetName string = 'worker-fleet-vnet'

@description('Virtual network address space.')
param addressPrefix string = '10.100.0.0/16'

@description('Worker subnet name.')
param subnetName string = 'workers'

@description('Worker subnet address prefix.')
param subnetAddressPrefix string = '10.100.0.0/24'

@description('Network security group name.')
param nsgName string = '${vnetName}-nsg'

@description('NAT Gateway name.')
param natGatewayName string = '${vnetName}-nat'

@description('Static outbound public IP name.')
param publicIpName string = '${vnetName}-nat-ip'

resource nsg 'Microsoft.Network/networkSecurityGroups@2024-05-01' = {
  name: nsgName
  location: location
  properties: {
    securityRules: [
      {
        name: 'DenyAllInbound'
        properties: {
          description: 'Workers use outbound Tailscale and relay paths; no VM receives unsolicited inbound traffic.'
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

resource publicIp 'Microsoft.Network/publicIPAddresses@2024-05-01' = {
  name: publicIpName
  location: location
  sku: {
    name: 'Standard'
  }
  properties: {
    publicIPAllocationMethod: 'Static'
    publicIPAddressVersion: 'IPv4'
  }
}

resource natGateway 'Microsoft.Network/natGateways@2024-05-01' = {
  name: natGatewayName
  location: location
  sku: {
    name: 'Standard'
  }
  properties: {
    idleTimeoutInMinutes: 10
    publicIpAddresses: [
      {
        id: publicIp.id
      }
    ]
  }
}

resource vnet 'Microsoft.Network/virtualNetworks@2024-05-01' = {
  name: vnetName
  location: location
  properties: {
    addressSpace: {
      addressPrefixes: [
        addressPrefix
      ]
    }
    subnets: [
      {
        name: subnetName
        properties: {
          addressPrefix: subnetAddressPrefix
          defaultOutboundAccess: false
          networkSecurityGroup: {
            id: nsg.id
          }
          natGateway: {
            id: natGateway.id
          }
        }
      }
    ]
  }
}

output vnetId string = vnet.id
output subnetId string = '${vnet.id}/subnets/${subnetName}'
output natGatewayId string = natGateway.id
output publicIpId string = publicIp.id
