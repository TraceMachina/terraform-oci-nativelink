# MVP example: NativeLink on Oracle Kubernetes Engine

Tier `mvp`: the CAS and RBE scheduler on one system node and two build workers,
one per worker node, with the CAS on an OCI block volume. Every image this tier
runs is public. The license token is still needed to pull the chart.

## Run it

```sh
cp terraform.tfvars.example terraform.tfvars   # set the OCIDs, region and CLI profile
export TF_VAR_nativelink_license_token="..."
export TF_VAR_api_allowed_cidrs="[\"$(curl -4 -s https://ipinfo.io/ip)/32\"]"   # or set it in terraform.tfvars
terraform init
terraform apply
```

What you need before you start, and how to check the deployment afterwards,
are in the [module README](https://github.com/TraceMachina/terraform-oci-nativelink#readme).
