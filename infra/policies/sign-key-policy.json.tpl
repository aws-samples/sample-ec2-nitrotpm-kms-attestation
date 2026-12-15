{"Version":"2012-10-17","Statement":[
 {"Sid":"AccountRoot","Effect":"Allow","Principal":{"AWS":"arn:aws:iam::__ACCOUNT__:root"},"Action":"kms:*","Resource":"*"},
 {"Sid":"CiSigner","Effect":"Allow","Principal":{"AWS":"__OPERATOR_ARN__"},
  "Action":["kms:Sign","kms:GetPublicKey","kms:DescribeKey"],"Resource":"*"},
 {"Sid":"DenySignExceptSigner","Effect":"Deny","Principal":"*","Action":"kms:Sign","Resource":"*",
  "Condition":{"ArnNotEquals":{"aws:PrincipalArn":"__OPERATOR_ARN__"}}}
]}
