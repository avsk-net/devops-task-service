# bucket is passed on the command line (it contains the AWS account ID):
#   terraform init -backend-config=environments/staging.backend.hcl \
#                  -backend-config="bucket=$(terraform -chdir=bootstrap output -raw state_bucket)"
key    = "devops-task/staging/terraform.tfstate"
region = "ap-southeast-1"
