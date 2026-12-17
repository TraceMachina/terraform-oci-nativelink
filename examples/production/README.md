# Production example: NativeLink on Oracle Kubernetes Engine

Tier `full` sized for a real fleet, with the worker provisioner, monitoring and
ingress. Its two pools on VM.Standard.E5.Flex add up to 24 OCPUs, so check the
tenancy's compute limits for that shape first, as the comment at the top of
`main.tf` shows.

## Run it

```sh
cp terraform.tfvars.example terraform.tfvars   # set the OCIDs, region and CLI profile
curl -fsSL https://curl.se/ca/cacert.pem -o ca-certificates.crt   # CA bundle for object storage
export TF_VAR_nativelink_license_token="..."
export TF_VAR_api_allowed_cidrs="[\"$(curl -4 -s https://ipinfo.io/ip)/32\"]"   # or set it in terraform.tfvars
terraform init
terraform apply
```

What you need before you start, and how to check the deployment afterwards,
are in the [module README](https://github.com/TraceMachina/terraform-oci-nativelink#readme).
