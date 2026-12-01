# Event-driven attendance processing on AWS

A CSV upload to a private S3 input bucket invokes a Python Lambda in Sydney (`ap-southeast-2`). It writes a JSON summary to a private, versioned output bucket and logs the outcome to CloudWatch. Terraform creates the whole pipeline. This version uses Sydney because AWS assigned the Free plan project to Sydney. The assignment specifies Mumbai, so disclose the region change in your submission.

## 1. Before deploying

Confirm the project is on the AWS Free plan. Enable MFA on the sign-in identity. The assignment asks for a USD 1 budget alert. If the project does not expose AWS Budgets, record that limitation in the report and monitor credits in AWS Settings.

Run the following from this project folder after signing in with `aws login --profile attendance-lab` and selecting your Sydney project in the browser. Keep credentials on your machine and out of Git.

```powershell
$env:AWS_PROFILE = 'attendance-lab'
aws sts get-caller-identity --region ap-southeast-2
$env:TF_VAR_register_number = 'replace-with-your-lowercase-register-number'
terraform init
terraform fmt -check
terraform validate
terraform plan -out=attendance.tfplan
terraform apply attendance.tfplan
```

Replace the example value before planning. If S3 reports the name is taken, append a short unique suffix to your register number. The plan lists proposed creates, updates and deletes. A fresh deployment should show 13 resources to add, with no changes or destroys. Capture the plan and then capture the two buckets in the S3 console. AWS recommends waiting 15 minutes after enabling versioning for the first time before writing objects.

## 2. Run the tests

```powershell
$inputBucket = terraform output -raw input_bucket
$outputBucket = terraform output -raw output_bucket
$logGroup = terraform output -raw log_group

aws s3 cp .\samples\valid.csv "s3://$inputBucket/valid.csv" --region ap-southeast-2
aws s3 cp .\samples\missing-column.csv "s3://$inputBucket/missing-column.csv" --region ap-southeast-2
aws s3 cp .\samples\notes.txt "s3://$inputBucket/notes.txt" --region ap-southeast-2
aws s3 ls "s3://$outputBucket/" --region ap-southeast-2
aws logs tail "$logGroup" --since 1h --region ap-southeast-2
```

The S3 trigger is asynchronous. Refresh or rerun the last two commands if the results have yet to appear. The valid file should produce three students, a mean of 78.33%, and one student below 75%, Ravi at 70%. Meera is exactly at 75%. The two invalid files should leave warning entries only. Capture the output object, its JSON contents, and the CloudWatch success and warning lines.

Upload valid.csv again using the same input key and verify that the output contains two distinct summaries. The name uses the input stem, UTC event timestamp and S3 sequencer. Input versioning lets Lambda read the exact upload that generated an event. The conditional write gives retried notifications the same key without overwriting it.

## 3. Measure upload-to-output latency

Wait 20 minutes after the last invocation, run the first upload, then run the second upload immediately after the first summary appears. Use identical contents and different keys to identify the measurements. The script measures from upload completion to the first successful listing and includes polling and CLI overhead.

```powershell
function Measure-AttendanceUpload([string]$label) {
  $key = "$label-$([guid]::NewGuid().ToString('N')).csv"
  $prefix = [IO.Path]::GetFileNameWithoutExtension($key) + '-'
  aws s3 cp .\samples\valid.csv "s3://$inputBucket/$key" --region ap-southeast-2 --only-show-errors
  if ($LASTEXITCODE -ne 0) { throw "Upload failed for $key" }

  $timer = [Diagnostics.Stopwatch]::StartNew()
  do {
    $items = aws s3api list-objects-v2 --bucket $outputBucket --prefix $prefix --region ap-southeast-2 --query KeyCount --output text
    if ($LASTEXITCODE -ne 0) { throw "Could not list the output bucket" }
    if ([int]$items -gt 0) { break }
    Start-Sleep -Milliseconds 500
  } while ($timer.Elapsed.TotalSeconds -lt 60)
  if ([int]$items -eq 0) { throw "No summary after 60 seconds for $key" }

  [PSCustomObject]@{ Upload = $label; Seconds = [math]::Round($timer.Elapsed.TotalSeconds, 2) }
}

Measure-AttendanceUpload 'after-idle'
Measure-AttendanceUpload 'immediate'
```

Record your actual timings and inspect each invocation's CloudWatch REPORT line for Init Duration. An idle period does not guarantee a cold start. The end-to-end measurement includes S3 delivery and output polling in addition to Lambda runtime.

## 4. Clean up after capturing evidence

```powershell
terraform destroy
```

The assignment expects deletion of nonempty buckets to fail on the first attempt. S3 requires removal of all object versions and delete markers first. If the destroy partially succeeds, apply from the same project and state with the cleanup flag. Terraform may temporarily recreate resources removed by the first attempt.

```powershell
$env:TF_VAR_force_destroy = 'true'
terraform apply
terraform destroy
Remove-Item Env:TF_VAR_force_destroy
terraform state list
```

Review both confirmation prompts. The final destroy permanently deletes the lab's files and object versions. Verify in S3, Lambda, IAM and CloudWatch that the lab resources are gone, then capture the cleanup screenshots. Do not upload state, saved plans, credentials or deployment ZIPs to Git. The README, Terraform, Lambda code, provider lock file if generated, and samples belong in the submission repository.
