
#===============================================================================================
#RANDOM ID AND LOCALS
#===============================================================================================

#Creating random id for the resources to keep the resource names unique#
resource "random_id" "suffix" {
  byte_length = 4

}

locals {
  website_bucket  = "source-bucket-${random_id.suffix.hex}"
  artifact_bucket = "build-bucket-${random_id.suffix.hex}"
}

#===============================================================================================
#S3 BUCKETS
#===============================================================================================

#SOURCE BUCKET
resource "aws_s3_bucket" "source_bucket" {
  bucket        = local.website_bucket
  force_destroy = true

}

resource "aws_s3_bucket_public_access_block" "source_bucket" {
  bucket = aws_s3_bucket.source_bucket.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "source_bucket_encryp" {
  bucket = aws_s3_bucket.source_bucket.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }

}

#ARTIFACT BUCKET
resource "aws_s3_bucket" "build_bucket" {
  bucket        = local.artifact_bucket
  force_destroy = true

}

resource "aws_s3_bucket_public_access_block" "build_bucket" {
  bucket = aws_s3_bucket.build_bucket.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "build_bucket_encryp" {
  bucket = aws_s3_bucket.build_bucket.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }

}

#===============================================================================================
#CLOUDFRONT
#===============================================================================================

#CLOUDFRONT ORIGIN ACCESS CONTROL 
resource "aws_cloudfront_origin_access_control" "oac" {
  name                              = "static-site-oac-${random_id.suffix.hex}"
  origin_access_control_origin_type = "s3"
  signing_behavior                  = "always"
  signing_protocol                  = "sigv4"
}


#CLOUDFRONT DISTRIBUTION
resource "aws_cloudfront_distribution" "cfd" {
  enabled             = true
  default_root_object = "index.html"

  origin {
    domain_name              = aws_s3_bucket.source_bucket.bucket_regional_domain_name
    origin_id                = "s3-origin"
    origin_access_control_id = aws_cloudfront_origin_access_control.oac.id
  }

  default_cache_behavior {
    target_origin_id       = "s3-origin"
    viewer_protocol_policy = "redirect-to-https"
    allowed_methods        = ["GET", "HEAD"]
    cached_methods         = ["GET", "HEAD"]

    forwarded_values {
      query_string = false
      cookies {
        forward = "none"
      }
    }
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    cloudfront_default_certificate = true
  }
  custom_error_response {
    error_code         = 403
    response_code      = 200
    response_page_path = "/index.html"
  }

  custom_error_response {
    error_code         = 404
    response_code      = 200
    response_page_path = "/index.html"
  }
}


#CLOUDFRONT POLICY TO ACCESS S3
resource "aws_s3_bucket_policy" "allow_cloudfront" {
  bucket = aws_s3_bucket.source_bucket.id

  policy = jsonencode({
    Version = "2012-10-17",
    Statement = [{
      Effect = "Allow",
      Principal = {
        Service = "cloudfront.amazonaws.com"
      },
      Action   = "s3:GetObject",
      Resource = "${aws_s3_bucket.source_bucket.arn}/*",
      Condition = {
        StringEquals = {
          "AWS:SourceArn" = aws_cloudfront_distribution.cfd.arn
        }
      }
    }]
  })
}


#===============================================================================================
#CODE BUILD
#===============================================================================================

resource "aws_codebuild_project" "build" {
  name         = "static-site-build"
  service_role = aws_iam_role.build_role.arn

  artifacts {
    type = "CODEPIPELINE"
  }

  environment {
    compute_type = "BUILD_GENERAL1_SMALL"
    image        = "aws/codebuild/standard:5.0"
    type         = "LINUX_CONTAINER"
    environment_variable {
      name  = "DISTRIBUTION_ID"
      value = aws_cloudfront_distribution.cfd.id
    }
  }


  source {
    type      = "CODEPIPELINE"
    buildspec = "buildspec.yml"
  }
}

#===============================================================================================
#IAM CODEBUILD
#===============================================================================================


resource "aws_iam_role" "build_role" {
  name = "build_role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Action = "sts:AssumeRole"
        Effect = "Allow"
        Sid    = ""
        Principal = {
          Service = "codebuild.amazonaws.com"
        }
      }
    ]
  })
}


#===============================================================================================
#CODEBUILD PERMISSION POLICY
#===============================================================================================

resource "aws_iam_policy" "build_policy" {
  name = "build-policy"

  policy = jsonencode({
    Version = "2012-10-17",
    Statement = [

      # S3 access (artifact & website bucket)
      {
        Effect = "Allow",
        Action = [
          "s3:GetObject",
          "s3:PutObject",
          "s3:GetBucketLocation",
          "s3:ListBucket"
        ],
        Resource = [
          "${aws_s3_bucket.source_bucket.arn}",
          "${aws_s3_bucket.source_bucket.arn}/*",
          "${aws_s3_bucket.build_bucket.arn}",
          "${aws_s3_bucket.build_bucket.arn}/*"
        ]
      },

      # CloudWatch logs
      {
        Effect = "Allow",
        Action = [
          "logs:CreateLogGroup",
          "logs:CreateLogStream",
          "logs:PutLogEvents"
        ],
        Resource = "*"
      },
      #CloudFront Invalidation
      {
        Effect = "Allow",
        Action = [
          "cloudfront:CreateInvalidation"
        ],
        Resource = "*"
      }
    ]
  })
}

#===============================================================================================
#CODEBUILD POLICY ATTACHMENT
#===============================================================================================

resource "aws_iam_role_policy_attachment" "build_attach" {
  role       = aws_iam_role.build_role.name
  policy_arn = aws_iam_policy.build_policy.arn
}



#===============================================================================================
#CODE PIPELINE
#===============================================================================================

resource "aws_codepipeline" "pipeline" {
  name     = "static-site-pipeline"
  role_arn = aws_iam_role.pipeline_role.arn

  # 1. UPGRADE TO V2
  pipeline_type  = "V2"
  execution_mode = "SUPERSEDED"

  artifact_store {
    location = aws_s3_bucket.build_bucket.bucket
    type     = "S3"
  }

  stage {
    name = "Source"

    action {
      name             = "Source"
      category         = "Source"
      owner            = "AWS"
      provider         = "CodeStarSourceConnection"
      version          = "1"
      output_artifacts = ["source_output"]

      configuration = {
        ConnectionArn    = aws_codestarconnections_connection.github.arn
        FullRepositoryId = "gama-engine/cicd-static-site" # Format: username/repo-name
        BranchName       = "main"
        # REMOVED: OAuthToken, Owner, Repo
        OutputArtifactFormat = "CODE_ZIP" # Standard for static sites
      }
    }
  }


  stage {
    name = "Build"

    action {
      name             = "Build"
      category         = "Build"
      owner            = "AWS"
      provider         = "CodeBuild"
      input_artifacts  = ["source_output"]
      output_artifacts = ["build_output"]
      version          = "1"

      configuration = {
        ProjectName = aws_codebuild_project.build.name
      }
    }
  }

  stage {
    name = "Deploy"

    action {
      name            = "Deploy"
      category        = "Deploy"
      owner           = "AWS"
      provider        = "S3"
      input_artifacts = ["build_output"]
      version         = "1"

      configuration = {
        BucketName = aws_s3_bucket.source_bucket.bucket
        Extract    = "true"
      }
    }
  }
}


#===============================================================================================
#IAM ROLE CODEPIPELINE
#===============================================================================================

resource "aws_iam_role" "pipeline_role" {
  name = "pipeline-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17",
    Statement = [{
      Effect = "Allow",
      Principal = {
        Service = "codepipeline.amazonaws.com"
      },
      Action = "sts:AssumeRole"
    }]
  })
}


#===============================================================================================
#CODEPIPELINE PERMISSION POLICY
#===============================================================================================


resource "aws_iam_policy" "pipeline_policy" {
  name = "pipeline-policy"

  policy = jsonencode({
    Version = "2012-10-17",
    Statement = [

      # S3 artifact bucket access
      {
        Effect = "Allow",
        Action = [
          "s3:GetObject",
          "s3:PutObject",
          "s3:GetBucketLocation"
        ],
        Resource = [
          "${aws_s3_bucket.build_bucket.arn}",
          "${aws_s3_bucket.build_bucket.arn}/*"
        ]
      },

      # Deploy to website bucket
      {
        Effect = "Allow",
        Action = [
          "s3:PutObject"
        ],
        Resource = [
          "${aws_s3_bucket.source_bucket.arn}/*"
        ]
      },

      # Trigger CodeBuild
      {
        Effect = "Allow",
        Action = [
          "codebuild:StartBuild",
          "codebuild:BatchGetBuilds"
        ],
        Resource = "*",
      },
      {
        Effect = "Allow",
        Action = [
          "codestar-connections:UseConnection"
        ],
        Resource = "*"
      }

    ]
  })
}

#===============================================================================================
#CODEPIPELINE POLICY ATTACHMENT
#===============================================================================================

resource "aws_iam_role_policy_attachment" "pipeline_attach" {
  role       = aws_iam_role.pipeline_role.name
  policy_arn = aws_iam_policy.pipeline_policy.arn
}


resource "aws_codestarconnections_connection" "github" {
  name          = "github-connection"
  provider_type = "GitHub"
}
