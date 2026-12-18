variable "create_lambdas" {
  description = "If true, create Lambda functions from the S3 artifact. Set to false to skip creation (useful if the S3 object isn't uploaded yet)."
  type        = bool
  default     = true
}

locals {
  # If the top-level variable `create_lambdas` is defined elsewhere this will
  # use that value. If it's not defined, default to false to avoid trying to
  # create Lambda functions when the S3 object isn't present.
  create_lambdas_flag = try(var.create_lambdas, false)

  lambda_function_key = "FryRankLambda.zip"
  lambda_functions = {
    get_all_reviews = {
      name    = "getAllReviews",
      handler = "com.fryrank.handler.GetAllReviewsHandler"
    },
    put_reaction = {
      name    = "putReaction",
      handler = "com.fryrank.handler.PutReactionHandler"
    },
    add_new_review = {
      name    = "addNewReview",
      handler = "com.fryrank.handler.AddNewReviewForRestaurantHandler"
    }
    delete_review = {
      name    = "deleteReview",
      handler = "com.fryrank.handler.DeleteReviewHandler"
    }
    get_aggregate_review_information = {
      name    = "getAggregateReviewInformation",
      handler = "com.fryrank.handler.GetAggregateReviewInformationHandler"
    },
    get_top_reviews = {
      name    = "getRecentReviews",
      handler = "com.fryrank.handler.GetRecentReviewsHandler"
    },
    get_public_user_metadata = {
      name    = "getPublicUserMetadata",
      handler = "com.fryrank.handler.GetPublicUserMetadataHandler"
    },
    put_public_user_metadata = {
      name    = "putPublicUserMetadata",
      handler = "com.fryrank.handler.PutPublicUserMetadataHandler"
    },
    upsert_public_user_metadata = {
      name    = "upsertPublicUserMetadata",
      handler = "com.fryrank.handler.UpsertPublicUserMetadataHandler"
    },
    get_recommended_restaurants = {
      name    = "getRecommendedRestaurants",
      handler = "com.fryrank.handler.GetRecommendedRestaurantsHandler"
    }
  }
}

data "aws_iam_policy_document" "assume_role_policy_document" {
  statement {
    effect = "Allow"
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
    actions = ["sts:AssumeRole"]
  }
}

data "aws_iam_policy_document" "ssm_access_policy_document" {
  statement {
    actions = [
      "ssm:GetParameter"
    ]
    resources = [
      data.aws_ssm_parameter.database_uri.arn,
      data.aws_ssm_parameter.google_auth_key.arn,
      aws_ssm_parameter.disable_auth.arn
    ]
  }
}

resource "aws_iam_role" "lambda_execution_role" {
  name               = "lambda_execution_role"
  assume_role_policy = data.aws_iam_policy_document.assume_role_policy_document.json
}

# Note: The Lambda code zip file (FryRankLambda.zip) must be uploaded to the S3 bucket
# before the Lambda functions can be created. This is typically done by:
# 1. Running your CodePipeline/CodeBuild process first, OR
# 2. Manually uploading: aws s3 cp FryRankLambda.zip s3://<bucket-name>/FryRankLambda.zip
# The bucket is created by Terraform, but the file must exist before Lambda functions are created.

resource "aws_iam_role_policy" "logging_policy" {
  name = "lambda-logs"
  role = aws_iam_role.lambda_execution_role.name
  policy = jsonencode({
    "Statement" : [
      {
        "Action" : [
          "logs:CreateLogGroup",
          "logs:CreateLogStream",
          "logs:PutLogEvents",
        ],
        "Effect" : "Allow",
        "Resource" : "arn:aws:logs:*:*:*",
      }
    ]
  })
}

resource "aws_iam_role_policy" "xray_write_policy" {
  name = "lambda-xray"
  role = aws_iam_role.lambda_execution_role.name
  policy = jsonencode({
    "Version" : "2012-10-17",
    "Statement" : [
      {
        "Effect" : "Allow",
        "Action" : [
          "xray:PutTraceSegments",
          "xray:PutTelemetryRecords",
          "xray:GetSamplingRules",
          "xray:GetSamplingTargets",
          "xray:GetSamplingStatisticSummaries"
        ],
        "Resource" : "*"
      }
    ]
  })
}

resource "aws_iam_role_policy" "ssm_access_policy" {
  role   = aws_iam_role.lambda_execution_role.id
  policy = data.aws_iam_policy_document.ssm_access_policy_document.json
}

resource "aws_lambda_permission" "fryrank_api_lambda_permission" {
  # Only create Lambda permissions when lambda creation is enabled.
  for_each      = local.create_lambdas_flag ? local.lambda_functions : {}
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.fryrank_api_lambdas[each.key].function_name
  qualifier     = aws_lambda_alias.fryrank_api_lambdas_live[each.key].name
  principal     = "apigateway.amazonaws.com"

  # The /* part allows invocation from any stage, method and resource path
  # within API Gateway.
  source_arn = "${aws_api_gateway_rest_api.fryrank_api.execution_arn}/*"

  # Explicitly depend on the Lambda function being created first
  depends_on = [aws_lambda_alias.fryrank_api_lambdas_live]
}


resource "aws_lambda_function" "fryrank_api_lambdas" {
  # If the file is not in the current working directory you will need to include a
  # path.module in the filename.

  # Only create Lambda function resources when lambda creation is enabled.
  # When disabled, the for_each becomes an empty map and no functions are created.
  for_each      = local.create_lambdas_flag ? local.lambda_functions : {}
  function_name = each.value.name
  role          = aws_iam_role.lambda_execution_role.arn
  handler       = each.value.handler

  # Reference the bucket and key directly instead of using a data source
  # This allows the bucket to be created first, then the Lambda code can be uploaded
  # and the functions created/updated in a subsequent apply
  s3_bucket = module.fryrank_lambda_function_bucket.s3_bucket_id
  s3_key    = local.lambda_function_key

  runtime     = "java21"
  description = ""
  publish     = true
  timeout     = 29
  memory_size = 1024

  tracing_config {
    mode = "Active"
  }

  # Enable SnapStart for Java functions. SnapStart is applied to published versions.
  snap_start {
    apply_on = "PublishedVersions"
  }

  environment {
    variables = {
      "SSM_DATABASE_URI_PARAMETER_KEY"     = "DATABASE_URI",
      "SSM_GOOGLE_CLIENT_ID_PARAMETER_KEY" = "GOOGLE_AUTH_KEY",
      "SSM_DISABLE_AUTH_PARAMETER_KEY"     = "DISABLE_AUTH"
    }
  }
}

resource "aws_lambda_alias" "fryrank_api_lambdas_live" {
  for_each         = aws_lambda_function.fryrank_api_lambdas
  name             = "live"
  function_name    = each.value.function_name
  function_version = each.value.version
}
