# WORK IN PROGRESS
# Azure VM Template for ProxMox/Ludus

This will deploy a VM with nested virtualization into Azure that will support running ProxMox/Ludus.  

It will":

- create 3x (changeable via parameter) proxmox hosts with configure vm size
- create an nfs server with configured vm size
  - add a 1TB data volume formatted and shared via nfs
- create an app server with configured vm dize
- add a 1TB data disk formatted and mounted at /var/lib/vz
- Allow SSH and Wireguard access from the defined block of IP/CIDR addresses 


Copy main.parameters.json-template to main.parameters.json and edit as needed