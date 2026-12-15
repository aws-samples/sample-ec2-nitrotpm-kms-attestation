#!/usr/bin/env python3
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""lp/admin/policy-selftest.py - read-only self-test of the RENDERED policies (iam:SimulateCustomPolicy, nothing is changed in IAM).
Run after `lp/admin/apply-policies.sh <role> --render-only` (default managed mode or --inline):
    PREFIX=nitrotpmec2 ACCOUNT=<acct> REGION=<region> [SCHEME=a|b] python3 lp/admin/policy-selftest.py
Scheme: the rendered policies are scheme-specific (lp/policy/README.md; apply-policies.sh renders with SCHEME of lp.env). The
scheme is read from the rendered ops policy (statement S3Bucket present = b) and must match SCHEME when that is set. The cases
of the scheme-specific grants (S3Bucket, S3Releases, the alias/<P>-sign entries of ReadKmsAlias / KmsAlias, the boundary's
InstB* / InstA* statements) expect allowed for their own scheme and implicitDeny for the other one.
Labels:
  ops       the ops policy (<P>-ops [+ <P>-ops-2 ...] or the inline <P>-ops) alone
  boundary  the permissions boundary <P>-boundary alone, called as one of the roles ops creates (aws:PrincipalArn)
  instance  the instance role inline policy (as infra/40-iam.sh writes it) evaluated with the boundary
  builder   the build host role inline policy (the heredoc in infra/10-builder.sh) evaluated with the boundary
  eks       (only when ../eks-sample/lp/policy/rendered/nitrotpmpoc-ops*.json exist, i.e. the rendered ops policy of the EKS sample in this series) the EKS ops policy on OUR resources
Cross-prefix cases: every write action of the ops policy, on resources of the EKS deployment (nitrotpmpoc) and of another
EC2 lp prefix (nitrotpmec2a, or nitrotpmec2 when PREFIX is nitrotpmec2a), must be implicitDeny (one exception, by design:
no exception: the ops policy has no explicit Deny that names its own prefix, see 'union' below).
Union cases (label union): the positive (allowed) ops cases of THIS prefix evaluated against this prefix's ops policy
TOGETHER with the rendered ops policies of the other EC2 lp prefix (and of the EKS sample, nitrotpmpoc, when rendered):
an explicit Deny in another set must not take away anything this prefix needs when both sets are on the same role.
The EC2 union is part of `bad`. The EKS union (label union-eks) is reported as CONFLICT lines and a separate count
(`eks-conflicts <n>`, not in `bad`): the EKS policies are not part of this package. Label eks: the EKS policy on our
resources must DENY (implicit or explicit).
Read cases (see lp/policy/README.md): every read statement is tested
with its realistic resource and context (ReadRegional: aws:RequestedRegion; ReadKmsOwn: key ARN + aws:ResourceTag/Project;
ReadKmsAlias: kms:RequestAlias; ReadIamOwn: our role / profile / boundary names; ReadOpsSelf: the ops role, its name read from
the rendered policy; ReadSecretsOwn: secret:<P>/*) and negatively: foreign / untagged keys, foreign role / profile / policy
names, SimulatePrincipalPolicy on another principal, foreign secrets, another region / account, other prefixes.
Each case: expected decision (allowed / implicitDeny / explicitDeny) for one action + resource + context. Output lines
  OK|BAD [label] <action> <resource> -> <decision> (want <decision>)
and a final `cases: ops <n> boundary <n> instance <n> builder <n> [eks <n>] bad <n>`; exit 1 if any case differs.
Add a case whenever a statement is added (lp/policy/README.md lists the statements)."""
import json, os, re, sys
from concurrent.futures import ThreadPoolExecutor
try:
    import boto3
    from botocore.config import Config
except ImportError:
    sys.exit('policy-selftest.py needs boto3 (pip3 install boto3) and AWS credentials; it calls iam:SimulateCustomPolicy')

P = os.environ.get('PREFIX', 'nitrotpmec2'); A = os.environ['ACCOUNT']; R = os.environ['REGION']
OA_ID = ('2' if A[:1] == '1' else '1') * 12   # an account id that differs from ACCOUNT (the "other account" cases)
HERE = os.path.dirname(os.path.abspath(__file__)); ROOT = os.path.join(HERE, '..', '..')
D = os.path.join(HERE, '..', 'policy', 'rendered')

def load_ops(d, p):
    names = [f'{p}-ops.json'] + sorted((f for f in os.listdir(d) if re.fullmatch(re.escape(p) + r'-ops-[0-9]+\.json', f)),
                                       key=lambda f: int(f.rsplit('-', 1)[1].split('.')[0]))
    return [open(os.path.join(d, f)).read() for f in names if os.path.exists(os.path.join(d, f))]

pols = load_ops(D, P)
bpol = open(os.path.join(D, f'{P}-boundary.json')).read()
if not pols: sys.exit(f'no rendered ops policy in {D} (run lp/admin/apply-policies.sh <role> --render-only)')
stm = {s.get('Sid'): s for pp in pols for s in json.loads(pp)['Statement']}
SCHEME = 'b' if 'S3Bucket' in stm else 'a'
if os.environ.get('SCHEME', SCHEME) != SCHEME:
    sys.exit(f"SCHEME={os.environ['SCHEME']} but the rendered ops policy in {D} is scheme {SCHEME} (render again with that lp.env)")
BW = 'allowed' if SCHEME == 'b' else 'implicitDeny'   # expected decision of a scheme B only grant
AW = 'allowed' if SCHEME == 'a' else 'implicitDeny'   # expected decision of a scheme A only grant (boundary instance statements)
def need(sid):
    if sid not in stm: return None
    return stm[sid]
# values that were rendered into the policy from lp.env
try:
    VPC = re.search(r'vpc/(vpc-[0-9a-z]+)', ''.join(pols)).group(1)
    SUBNETS = sorted(set(re.findall(r'subnet/(subnet-[0-9a-z]+)', ''.join(pols))))
    TYPES = need('Ec2RunInstance')['Condition']['StringEquals']['ec2:InstanceType']
except (AttributeError, TypeError, KeyError):
    VPC, SUBNETS, TYPES = 'vpc-xxxxxxxx', ['subnet-xxxxxxxx'], ['c7i.2xlarge', 'm8a.large']   # empty / broken templates
try:   # the ops role name rendered into ReadOpsSelf (apply-policies.sh <ops-role-name>)
    OPS = need('ReadOpsSelf')['Resource'][0].split(':role/', 1)[1]
except (TypeError, KeyError, IndexError):
    OPS = 'ops-role'
OTHERS = ['nitrotpmpoc', 'nitrotpmec2a' if P != 'nitrotpmec2a' else 'nitrotpmec2']

def c(name, vals, typ='string'): return f'ContextKeyName={name},ContextKeyValues={vals},ContextKeyType={typ}'
IAM = boto3.client('iam', region_name=R, config=Config(retries={'max_attempts': 10, 'mode': 'standard'}, max_pool_connections=32))
def ctx_entry(e):   # 'ContextKeyName=n,ContextKeyValues=a,b,ContextKeyType=t' (the form c() writes) -> the API structure
    kv = dict(x.split('=', 1) for x in re.split(r',(?=ContextKey(?:Name|Values|Type)=)', e))
    return {'ContextKeyName': kv['ContextKeyName'], 'ContextKeyValues': kv['ContextKeyValues'].split(','), 'ContextKeyType': kv['ContextKeyType']}
def RTg(p): return c('aws:RequestTag/Project', p)
def RESg(p): return c('aws:ResourceTag/Project', p)
RT = RTg(P); RES = RESg(P); RG = c('aws:RequestedRegion', R)
TK = c('aws:TagKeys', 'Project', 'stringList'); TK2 = c('aws:TagKeys', 'Project,Name', 'stringList')
TKX = c('aws:TagKeys', 'Project,Owner', 'stringList'); RES_OTHER = RESg('someone-else')
IMDS = c('ec2:MetadataHttpTokens', 'required'); IMDS1 = c('ec2:MetadataHttpTokens', 'optional')
def IT(t): return c('ec2:InstanceType', t)
def SN(sn): return c('ec2:Subnet', ec2(f'subnet/{sn}'))
LTV = c('autoscaling:LaunchTemplateVersionSpecified', 'true', 'boolean')    # launch template version given as a number
LTV0 = c('autoscaling:LaunchTemplateVersionSpecified', 'false', 'boolean')  # $Latest / $Default
LCN = c('autoscaling:LaunchConfigurationName', f'{P}-lc')                    # a launch configuration is named
def CA(a): return c('ec2:CreateAction', a)
def PBg(p): return c('iam:PermissionsBoundary', f'arn:aws:iam::{A}:policy/{p}-boundary')
PB = PBg(P); PBX = c('iam:PermissionsBoundary', f'arn:aws:iam::{A}:policy/other-boundary')
SSMCORE = c('iam:PolicyARN', 'arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore')
def ec2(r): return f'arn:aws:ec2:{R}:{A}:{r}'
def ec2g(r): return f'arn:aws:ec2:{R}::{r}'          # image / snapshot ARNs have no account
def role(p, n): return f'arn:aws:iam::{A}:role/{p}-{n}'
def prof(p, n): return f'arn:aws:iam::{A}:instance-profile/{p}-{n}'
def sec(name): return f'arn:aws:secretsmanager:{R}:{A}:secret:{name}-AbCdEf'
def kalias(p, n): return f'arn:aws:kms:{R}:{A}:alias/{p}-{n}'
def bucket(p): return f'arn:aws:s3:::{p}-{A}-{R}'
def asg(n): return f'arn:aws:autoscaling:{R}:{A}:autoScalingGroup:11111111-2222-3333-4444-5555555555aa:autoScalingGroupName/{n}'
KEY = f'arn:aws:kms:{R}:{A}:key/11111111-2222-3333-4444-5555555555aa'
KEY_A = f'arn:aws:kms:{R}:{A}:key/aaaaaaaa-2222-3333-4444-5555555555aa'
KEY_NEW = f'arn:aws:kms:{R}:{A}:key/bbbbbbbb-2222-3333-4444-5555555555aa'   # the key CreateKey --tags is creating
KEY_OR = f'arn:aws:kms:us-east-1:{A}:key/11111111-2222-3333-4444-5555555555aa'    # same account, other region
KEY_OA = f'arn:aws:kms:{R}:{OA_ID}:key/11111111-2222-3333-4444-5555555555aa'  # other account
RG_OTHER = c('aws:RequestedRegion', 'us-east-1')
OPS_ARN = f'arn:aws:iam::{A}:role/{OPS}'
def RA(al): return c('kms:RequestAlias', al)
INST = ec2('instance/i-xxxxxxxxxxxxxxxxx')
B_ROLE = role(P, 'builder-role'); IA = role(P, 'a-role'); IAL = role(P, 'a-lab-role'); IB = role(P, 'b-role'); IBL = role(P, 'b-lab-role')
def PR(arn): return c('aws:PrincipalArn', arn)
BL = PR(B_ROLE)
def ALIAS(n, p=P): return c('kms:ResourceAliases', f'alias/{p}-{n}', 'stringList')

# ------------------------------------------------------------------------------------------------ ops policy
tests = [
 # --- RunInstances: every resource type of the call is authorised on its own
 ('allowed', 'ec2:RunInstances', ec2('instance/*'), [RT, TK2, IMDS, IT(TYPES[0])]),       # build host type
 ('allowed', 'ec2:RunInstances', ec2('instance/*'), [RT, TK2, IMDS, IT(TYPES[-1])]),      # instance type (ASG dry run with the launch template)
 ('implicitDeny', 'ec2:RunInstances', ec2('instance/*'), [RT, TK2, IMDS, IT('p5.48xlarge')]),
 ('implicitDeny', 'ec2:RunInstances', ec2('instance/*'), [RT, TK2, IMDS]),               # no instance type in the context
 ('implicitDeny', 'ec2:RunInstances', ec2('instance/*'), [RT, TK2, IMDS1, IT(TYPES[0])]), # IMDSv2 required
 ('implicitDeny', 'ec2:RunInstances', ec2('instance/*'), [RT, TK2, IT(TYPES[0])]),
 ('implicitDeny', 'ec2:RunInstances', ec2('instance/*'), [IMDS, IT(TYPES[0])]),          # untagged
 ('implicitDeny', 'ec2:RunInstances', ec2('instance/*'), [RT, TKX, IMDS, IT(TYPES[0])]), # extra tag key
 ('allowed', 'ec2:RunInstances', ec2('volume/*'), [RT, TK2]),
 *[('allowed', 'ec2:RunInstances', ec2('network-interface/*'), [RT, TK2, SN(s)]) for s in SUBNETS],   # ENI only in our subnets (Minor 3)
 ('implicitDeny', 'ec2:RunInstances', ec2('network-interface/*'), [RT, TK2]),            # no subnet in the context
 ('implicitDeny', 'ec2:RunInstances', ec2('network-interface/*'), [RT, TK2, SN('subnet-xxxxxxxxxxxxxxxxx')]),
 ('implicitDeny', 'ec2:RunInstances', ec2('network-interface/*'), [RT, TKX, SN(SUBNETS[0])]),
 ('implicitDeny', 'ec2:RunInstances', ec2('volume/*'), []),
 ('implicitDeny', 'ec2:RunInstances', ec2('network-interface/*'), [SN(SUBNETS[0])]),                   # LT / run-instances must tag the ENI
 ('allowed', 'ec2:RunInstances', ec2g('image/ami-xxxxxxxxxxxxxxxxx'), [c('ec2:Owner', 'amazon')]),   # official AL2023 (build host)
 ('allowed', 'ec2:RunInstances', ec2g('image/ami-xxxxxxxxxxxxxxxxx'), [c('ec2:Owner', A)]),          # our own AMIs
 ('implicitDeny', 'ec2:RunInstances', ec2g('image/ami-xxxxxxxxxxxxxxxxx'), [c('ec2:Owner', OA_ID)]),
 ('implicitDeny', 'ec2:RunInstances', ec2g('image/ami-xxxxxxxxxxxxxxxxx'), [c('ec2:Owner', 'aws-marketplace')]),
 *[('allowed', 'ec2:RunInstances', ec2(f'subnet/{s}'), []) for s in SUBNETS],
 ('implicitDeny', 'ec2:RunInstances', ec2('subnet/subnet-xxxxxxxxxxxxxxxxx'), []),
 ('allowed', 'ec2:RunInstances', ec2('security-group/sg-1'), [RES]),
 ('implicitDeny', 'ec2:RunInstances', ec2('security-group/sg-1'), []),                   # VPC default / foreign SG
 ('implicitDeny', 'ec2:RunInstances', ec2('security-group/sg-1'), [RT, TK2]),            # a request tag does not tag an existing SG
 ('allowed', 'ec2:RunInstances', ec2('launch-template/lt-1'), [RES]),
 ('implicitDeny', 'ec2:RunInstances', ec2('launch-template/lt-1'), [RES_OTHER]),
 ('allowed', 'ec2:RunInstances', ec2g('snapshot/snap-1'), [RES]),                        # root snapshot named in our launch template
 ('implicitDeny', 'ec2:RunInstances', ec2g('snapshot/snap-1'), [RT, TK2]),
 ('implicitDeny', 'ec2:RunInstances', ec2('key-pair/k'), [RES]),                         # no key pairs
 # --- create SG / launch template, tag on create only
 ('allowed', 'ec2:CreateSecurityGroup', ec2(f'vpc/{VPC}'), []),
 ('implicitDeny', 'ec2:CreateSecurityGroup', ec2('vpc/vpc-xxxxxxxxxxxxxxxxx'), []),
 ('allowed', 'ec2:CreateSecurityGroup', ec2('security-group/*'), [RT, TK2]),
 ('implicitDeny', 'ec2:CreateSecurityGroup', ec2('security-group/*'), []),
 ('allowed', 'ec2:CreateLaunchTemplate', ec2('launch-template/*'), [RT, TK2]),
 ('implicitDeny', 'ec2:CreateLaunchTemplate', ec2('launch-template/*'), [RT, TKX]),
 ('allowed', 'ec2:CreateTags', INST, [RT, TK2, CA('RunInstances')]),
 ('allowed', 'ec2:CreateTags', ec2('volume/vol-1'), [RT, TK2, CA('RunInstances')]),
 ('allowed', 'ec2:CreateTags', ec2('network-interface/eni-1'), [RT, TK2, CA('RunInstances')]),
 ('allowed', 'ec2:CreateTags', ec2('launch-template/lt-1'), [RT, TK2, CA('CreateLaunchTemplate')]),
 ('allowed', 'ec2:CreateTags', ec2('security-group/sg-1'), [RT, TK2, CA('CreateSecurityGroup')]),
 ('implicitDeny', 'ec2:CreateTags', INST, [RT, TK2]),                                    # tagging an existing resource
 ('implicitDeny', 'ec2:CreateTags', INST, [RT, TKX, CA('RunInstances')]),
 ('implicitDeny', 'ec2:CreateTags', ec2g('image/ami-1'), [RT, TK2, CA('RegisterImage')]), # AMIs are registered by the build host
 ('implicitDeny', 'ec2:CreateVolume', ec2('volume/*'), [RT, TK2]),                       # ops never creates volumes / snapshots / AMIs
 ('implicitDeny', 'ec2:CreateSnapshot', ec2g('snapshot/*'), [RT, TK2, RES]),
 ('implicitDeny', 'ec2:RegisterImage', ec2g('image/*'), [RT, TK2, RES]),
 ('implicitDeny', 'ec2:AttachVolume', ec2('volume/vol-1'), [RES, RG]),
 ('implicitDeny', 'ec2:CopyImage', ec2g('image/*'), [RT, TK2]),
 ('implicitDeny', 'ec2:ModifyInstanceAttribute', INST, [RES, RG]),
 ('implicitDeny', 'ec2:AuthorizeSecurityGroupIngress', ec2('security-group/sg-1'), [RES, RG]),
 # --- modify / delete only what carries Project=<P>
 *[('allowed', a, r, [RES, RG]) for a, r in [
    ('ec2:StartInstances', INST), ('ec2:StopInstances', INST), ('ec2:TerminateInstances', INST), ('ec2:GetConsoleOutput', INST),
    ('ec2:DeleteVolume', ec2('volume/vol-1')), ('ec2:DeregisterImage', ec2g('image/ami-1')), ('ec2:DeleteSnapshot', ec2g('snapshot/snap-1')),
    ('ec2:CreateLaunchTemplateVersion', ec2('launch-template/lt-1')), ('ec2:ModifyLaunchTemplate', ec2('launch-template/lt-1')),
    ('ec2:DeleteLaunchTemplate', ec2('launch-template/lt-1')), ('ec2:DeleteSecurityGroup', ec2('security-group/sg-1'))]],
 *[('implicitDeny', a, r, [RG]) for a, r in [
    ('ec2:TerminateInstances', INST), ('ec2:GetConsoleOutput', INST), ('ec2:DeregisterImage', ec2g('image/ami-1')),
    ('ec2:DeleteSnapshot', ec2g('snapshot/snap-1')), ('ec2:CreateLaunchTemplateVersion', ec2('launch-template/lt-1')),
    ('ec2:ModifyLaunchTemplate', ec2('launch-template/lt-1'))]],
 ('implicitDeny', 'ec2:TerminateInstances', INST, [RES, c('aws:RequestedRegion', 'us-east-1')]),
 ('implicitDeny', 'ec2:RebootInstances', INST, [RES, RG]),
 # --- Auto Scaling
 # Create / Update only with a numbered launch template version (privilege-escalation guard): with $Latest / $Default a later
 # CreateLaunchTemplateVersion would change what the service-linked role launches, without the caller's RunInstances / PassRole check
 ('allowed', 'autoscaling:CreateAutoScalingGroup', asg(f'{P}-b-prod'), [RT, TK2, LTV]),
 ('implicitDeny', 'autoscaling:CreateAutoScalingGroup', asg(f'{P}-b-prod'), [RT, TK2, LTV0]),   # $Latest / $Default
 ('implicitDeny', 'autoscaling:CreateAutoScalingGroup', asg(f'{P}-b-prod'), [RT, TK2]),         # key missing
 ('implicitDeny', 'autoscaling:CreateAutoScalingGroup', asg(f'{P}-b-prod'), [TK2, LTV]),
 ('implicitDeny', 'autoscaling:CreateAutoScalingGroup', asg('other-asg'), [RT, TK2, LTV]),
 ('implicitDeny', 'autoscaling:CreateAutoScalingGroup', asg(f'{P}-b-prod'), [RT, TKX, LTV]),
 ('allowed', 'autoscaling:UpdateAutoScalingGroup', asg(f'{P}-b-prod'), [RES, RG, LTV]),
 ('implicitDeny', 'autoscaling:UpdateAutoScalingGroup', asg(f'{P}-b-prod'), [RES, RG, LTV0]),
 ('implicitDeny', 'autoscaling:UpdateAutoScalingGroup', asg(f'{P}-b-prod'), [RES, RG]),         # key missing
 ('implicitDeny', 'autoscaling:UpdateAutoScalingGroup', asg(f'{P}-b-prod'), [RG, LTV]),
 ('implicitDeny', 'autoscaling:UpdateAutoScalingGroup', asg(f'{P}-b-prod'), [RES_OTHER, RG, LTV]),
 ('implicitDeny', 'autoscaling:UpdateAutoScalingGroup', asg(f'{P}-b-prod'), [RES, c('aws:RequestedRegion', 'us-east-1'), LTV]),
 ('explicitDeny', 'autoscaling:CreateAutoScalingGroup', asg(f'{P}-b-prod'), [RT, TK2, LTV, LCN]),    # DenyAsgLaunchConfig
 ('explicitDeny', 'autoscaling:CreateAutoScalingGroup', asg(f'{P}-b-prod'), [RT, TK2, LCN]),
 ('explicitDeny', 'autoscaling:UpdateAutoScalingGroup', asg(f'{P}-b-prod'), [RES, RG, LTV, LCN]),
 ('explicitDeny', 'autoscaling:UpdateAutoScalingGroup', asg(f'{P}-b-prod'), [RES, RG, LCN]),
 # no instance refresh at all (DesiredConfiguration could re-point the group to $Latest; the key is not supported there)
 ('implicitDeny', 'autoscaling:StartInstanceRefresh', asg(f'{P}-b-prod'), [RES, RG]),
 ('implicitDeny', 'autoscaling:StartInstanceRefresh', asg(f'{P}-b-prod'), [RES, RG, LTV]),
 ('allowed', 'autoscaling:CreateOrUpdateTags', asg(f'{P}-b-prod'), [RT, TK2]),            # tags of CreateAutoScalingGroup (no resource tag yet)
 ('allowed', 'autoscaling:CreateOrUpdateTags', asg(f'{P}-b-prod'), [RT, TK2, RES]),       # our own ASG
 ('implicitDeny', 'autoscaling:CreateOrUpdateTags', asg(f'{P}-x'), [RT, TK2, RES_OTHER]), # named <P>-x but tagged Project=other (I1)
 ('implicitDeny', 'autoscaling:CreateOrUpdateTags', asg('other-asg'), [RT, TK2]),        # cannot pull a foreign ASG into scope
 *[('allowed', a, asg(f'{P}-b-prod'), [RES, RG]) for a in ['autoscaling:DeleteAutoScalingGroup', 'autoscaling:TerminateInstanceInAutoScalingGroup']],
 *[('implicitDeny', a, asg(f'{P}-b-prod'), [RG]) for a in ['autoscaling:DeleteAutoScalingGroup', 'autoscaling:TerminateInstanceInAutoScalingGroup']],
 ('implicitDeny', 'autoscaling:SetDesiredCapacity', asg(f'{P}-b-prod'), [RES, RG]),
 ('allowed', 'autoscaling:DescribeInstanceRefreshes', '*', [RG]),
 ('allowed', 'iam:CreateServiceLinkedRole', f'arn:aws:iam::{A}:role/aws-service-role/autoscaling.amazonaws.com/AWSServiceRoleForAutoScaling',
  [c('iam:AWSServiceName', 'autoscaling.amazonaws.com')]),
 ('implicitDeny', 'iam:CreateServiceLinkedRole', f'arn:aws:iam::{A}:role/aws-service-role/eks.amazonaws.com/AWSServiceRoleForAmazonEKS',
  [c('iam:AWSServiceName', 'eks.amazonaws.com')]),
 # --- IAM
 *[('allowed', 'iam:CreateRole', r, [PB, RT, TK]) for r in [B_ROLE, IA, IAL, IB, IBL]],
 ('implicitDeny', 'iam:CreateRole', IB, [RT, TK]),                                       # without the boundary
 ('implicitDeny', 'iam:CreateRole', IB, [PBX, RT, TK]),
 ('implicitDeny', 'iam:CreateRole', IB, [PB, TK]),                                       # untagged
 ('implicitDeny', 'iam:CreateRole', role(P, 'admin'), [PB, RT, TK]),                     # <P>-* but not one of our role names
 ('implicitDeny', 'iam:CreateRole', role(P, 'ab-role'), [PB, RT, TK]),
 ('allowed', 'iam:TagRole', IB, [RT, TK]),
 ('allowed', 'iam:TagRole', IB, [RT, TK, RES]),
 ('implicitDeny', 'iam:TagRole', IB, [RT, TK, RES_OTHER]),                               # named like ours, tagged Project=other (I1)
 ('allowed', 'iam:TagInstanceProfile', prof(P, 'b-role'), [RT, TK]),
 ('implicitDeny', 'iam:TagInstanceProfile', prof(P, 'b-role'), [RT, TK, RES_OTHER]),
 ('implicitDeny', 'iam:TagRole', role(P, 'admin'), [RT, TK]),
 ('allowed', 'iam:CreateInstanceProfile', prof(P, 'b-role'), [RT, TK]),
 ('allowed', 'iam:CreateInstanceProfile', prof(P, 'builder-role'), [RT, TK]),
 ('implicitDeny', 'iam:CreateInstanceProfile', prof(P, 'other'), [RT, TK]),
 ('allowed', 'iam:AddRoleToInstanceProfile', prof(P, 'b-lab-role'), [RES]),
 ('implicitDeny', 'iam:AddRoleToInstanceProfile', prof(P, 'b-lab-role'), []),
 ('allowed', 'iam:PutRolePolicy', IB, [RES, PB]),
 ('allowed', 'iam:PutRolePolicy', B_ROLE, [RES, PB]),
 ('implicitDeny', 'iam:PutRolePolicy', IB, [RES]),                                       # role without our boundary
 ('implicitDeny', 'iam:PutRolePolicy', IB, [RES, PBX]),
 ('implicitDeny', 'iam:PutRolePolicy', IB, [PB]),                                        # untagged
 ('implicitDeny', 'iam:PutRolePolicy', role(P, 'admin'), [RES, PB]),
 ('allowed', 'iam:DeleteRolePolicy', IA, [RES, PB]),
 ('allowed', 'iam:DetachRolePolicy', IBL, [RES, PB]),
 ('implicitDeny', 'iam:DetachRolePolicy', IBL, [RES]),
 ('allowed', 'iam:AttachRolePolicy', IBL, [RES, PB, SSMCORE]),
 ('allowed', 'iam:AttachRolePolicy', B_ROLE, [RES, PB, SSMCORE]),
 ('implicitDeny', 'iam:AttachRolePolicy', IBL, [RES, PB, c('iam:PolicyARN', 'arn:aws:iam::aws:policy/AdministratorAccess')]),
 ('implicitDeny', 'iam:AttachRolePolicy', IBL, [RES, PB, c('iam:PolicyARN', f'arn:aws:iam::{A}:policy/{P}-ops')]),
 ('implicitDeny', 'iam:AttachRolePolicy', IBL, [RES, SSMCORE]),
 ('allowed', 'iam:DeleteRole', IB, [RES]),
 ('implicitDeny', 'iam:DeleteRole', IB, []),
 ('allowed', 'iam:RemoveRoleFromInstanceProfile', prof(P, 'b-role'), [RES]),
 ('allowed', 'iam:DeleteInstanceProfile', prof(P, 'builder-role'), [RES]),
 ('allowed', 'iam:PassRole', B_ROLE, [c('iam:PassedToService', 'ec2.amazonaws.com')]),
 ('allowed', 'iam:PassRole', IB, [c('iam:PassedToService', 'ec2.amazonaws.com')]),
 ('implicitDeny', 'iam:PassRole', IB, [c('iam:PassedToService', 'lambda.amazonaws.com')]),
 ('implicitDeny', 'iam:PassRole', role(P, 'admin'), [c('iam:PassedToService', 'ec2.amazonaws.com')]),
 ('implicitDeny', 'iam:PassRole', f'arn:aws:iam::{A}:role/other', [c('iam:PassedToService', 'ec2.amazonaws.com')]),
 ('explicitDeny', 'iam:PutRolePermissionsBoundary', IB, []),
 ('explicitDeny', 'iam:DeleteRolePermissionsBoundary', IB, []),
 ('explicitDeny', 'iam:CreatePolicyVersion', f'arn:aws:iam::{A}:policy/{P}-boundary', []),
 ('explicitDeny', 'iam:DeletePolicy', f'arn:aws:iam::{A}:policy/{P}-boundary', []),
 ('implicitDeny', 'iam:CreatePolicy', f'arn:aws:iam::{A}:policy/{P}-x', []),
 ('implicitDeny', 'iam:UpdateAssumeRolePolicy', IB, [RES]),
 ('allowed', 'iam:SimulatePrincipalPolicy', OPS_ARN, []),                                # lp/00-env-check.sh (ReadOpsSelf)
 ('allowed', 'iam:GetRole', OPS_ARN, []),                                                # env-check, operator_arn
 ('allowed', 'iam:ListAttachedRolePolicies', OPS_ARN, []),                               # env-check quota count
 ('allowed', 'iam:ListRolePolicies', OPS_ARN, []),
 ('allowed', 'iam:GetRole', f'arn:aws:iam::{A}:role/some/path/{OPS}', []),               # a role with a path
 *[('allowed', a, r, []) for r in [B_ROLE, IA, IAL, IB, IBL] for a in ['iam:GetRole', 'iam:GetRolePolicy', 'iam:ListRolePolicies',
    'iam:ListAttachedRolePolicies', 'iam:ListRoleTags', 'iam:ListInstanceProfilesForRole']],   # ReadIamOwn: name only, no tag (NoSuchEntity)
 *[('allowed', a, prof(P, n), []) for n in ['builder-role', 'a-role', 'b-lab-role'] for a in ['iam:GetInstanceProfile', 'iam:ListInstanceProfileTags']],
 ('allowed', 'iam:GetPolicy', f'arn:aws:iam::{A}:policy/{P}-boundary', []),
 # ReadIamOwn / ReadOpsSelf negatives: foreign roles / profiles / policies, simulating another principal
 *[('implicitDeny', a, r, []) for a in ['iam:GetRole', 'iam:ListRoleTags', 'iam:ListAttachedRolePolicies', 'iam:GetRolePolicy']
    for r in [f'arn:aws:iam::{A}:role/other', role(P, 'admin'), role(P, 'ab-role'), f'arn:aws:iam::{A}:role/x{OPS}',
              f'arn:aws:iam::{A}:role/{OPS}x', f'arn:aws:iam::{OA_ID}:role/{OPS}']],
 *[('implicitDeny', a, prof('other', 'b-role'), []) for a in ['iam:GetInstanceProfile', 'iam:ListInstanceProfileTags']],
 *[('implicitDeny', a, p, []) for a in ['iam:GetPolicy', 'iam:GetPolicyVersion'] for p in [f'arn:aws:iam::{A}:policy/other',
    f'arn:aws:iam::{A}:policy/{P}-ops', 'arn:aws:iam::aws:policy/AdministratorAccess']],
 *[('implicitDeny', 'iam:SimulatePrincipalPolicy', r, []) for r in [f'arn:aws:iam::{A}:role/other', B_ROLE, IB,
    f'arn:aws:iam::{A}:user/admin', f'arn:aws:iam::{OA_ID}:role/{OPS}']],
 ('implicitDeny', 'iam:ListRoleTags', OPS_ARN, []),                                      # ReadOpsSelf: only what env-check needs
 ('implicitDeny', 'iam:ListRoles', '*', []),
 # --- KMS (Sign / Encrypt / GetPublicKey come from the key policies, never from IAM)
 ('allowed', 'kms:CreateKey', '*', [RT, TK, RG]),
 ('implicitDeny', 'kms:CreateKey', '*', [RG]),
 ('implicitDeny', 'kms:CreateKey', '*', [RT, TK, c('aws:RequestedRegion', 'us-east-1')]),
 ('implicitDeny', 'kms:CreateKey', '*', [RT, TKX, RG]),
 ('allowed', 'kms:TagResource', KEY_NEW, [RT, TK, RG, RES]),                             # CreateKey --tags (KMS: request tags = new key's tags)
 ('implicitDeny', 'kms:TagResource', KEY_OR, [RT, TK, RG, RES]),                         # key in another region (KmsTagOnCreate: key/* of REGION)
 ('implicitDeny', 'kms:TagResource', KEY_OR, [RT, TK, RG_OTHER, RES]),
 ('implicitDeny', 'kms:TagResource', KEY_OA, [RT, TK, RG, RES]),                         # key in another account
 ('allowed', 'kms:TagResource', KEY, [RT, TK, RG, RES]),
 ('implicitDeny', 'kms:TagResource', '*', [RT, TK, RG]),                                 # untagged (foreign) key
 ('implicitDeny', 'kms:TagResource', KEY, [RT, TK, RG]),
 ('implicitDeny', 'kms:TagResource', KEY, [RT, TK, RG, RES_OTHER]),                      # foreign key -> our tag
 ('implicitDeny', 'kms:TagResource', KEY, [RT, TKX, RG, RES]),                            # a second tag key
 ('implicitDeny', 'kms:UntagResource', KEY, [TK, RES_OTHER]),
 ('implicitDeny', 'kms:UntagResource', KEY, [TK, RES]),
 (BW, 'kms:CreateAlias', kalias(P, 'sign'), []),                                       # KmsAlias [b] entry
 ('allowed', 'kms:CreateAlias', kalias(P, 'b-release'), []),
 ('allowed', 'kms:CreateAlias', KEY, [RES, RG]),
 ('implicitDeny', 'kms:CreateAlias', KEY, [RG]),
 ('implicitDeny', 'kms:CreateAlias', kalias(P, 'other'), []),
 ('implicitDeny', 'kms:CreateAlias', f'arn:aws:kms:{R}:{A}:alias/aws/ebs', []),
 ('allowed', 'kms:DeleteAlias', kalias(P, 'a-release'), []),
 ('allowed', 'kms:PutKeyPolicy', KEY, [RES, RG]),
 ('implicitDeny', 'kms:PutKeyPolicy', KEY, [RG]),
 ('allowed', 'kms:ScheduleKeyDeletion', KEY, [RES, RG]),
 ('implicitDeny', 'kms:ScheduleKeyDeletion', KEY, [RES_OTHER, RG]),
 *[('implicitDeny', a, KEY, [RES, RG]) for a in ['kms:Sign', 'kms:Encrypt', 'kms:Decrypt', 'kms:GetPublicKey', 'kms:ReEncryptFrom',
    'kms:CreateGrant', 'kms:CancelKeyDeletion', 'kms:DisableKey']],
 *[('allowed', a, KEY, [RES]) for a in ['kms:DescribeKey', 'kms:GetKeyPolicy', 'kms:ListResourceTags']],   # ReadKmsOwn
 *[('implicitDeny', a, KEY, cx) for a in ['kms:DescribeKey', 'kms:GetKeyPolicy', 'kms:ListResourceTags']
    for cx in [[], [RES_OTHER], *[[RESg(x)] for x in OTHERS]]],                         # untagged / foreign-tagged key
 *[('implicitDeny', a, k, [RES]) for a in ['kms:DescribeKey', 'kms:GetKeyPolicy', 'kms:ListResourceTags'] for k in [KEY_OR, KEY_OA]],
 (BW, 'kms:DescribeKey', KEY, [RA(f'alias/{P}-sign')]),                               # ReadKmsAlias [b] entry (sign key: scheme B)
 *[('allowed', 'kms:DescribeKey', KEY, [RA(f'alias/{P}-{n}')]) for n in ['a-release', 'b-release']],   # ReadKmsAlias (probe by alias)
 ('implicitDeny', 'kms:DescribeKey', KEY, [RA(f'alias/{P}-other')]),
 ('implicitDeny', 'kms:DescribeKey', KEY, [RA('alias/aws/ebs')]),
 *[('implicitDeny', 'kms:DescribeKey', KEY, [RA(f'alias/{x}-sign')]) for x in OTHERS],
 ('implicitDeny', 'kms:DescribeKey', KEY_OR, [RA(f'alias/{P}-sign')]),
 *[('implicitDeny', a, KEY, [RA(f'alias/{P}-sign')]) for a in ['kms:GetKeyPolicy', 'kms:ListResourceTags']],   # alias grants DescribeKey only
 ('allowed', 'kms:ListAliases', '*', [RG]),
 ('implicitDeny', 'kms:ListAliases', '*', [RG_OTHER]),
 ('implicitDeny', 'kms:ListKeys', '*', [RG]),
 # kms writes on keys of another region / account (ModifyDeleteTaggedKms: key/* of REGION + ACCOUNT)
 *[('implicitDeny', a, k, [RES, RG]) for a in ['kms:PutKeyPolicy', 'kms:ScheduleKeyDeletion', 'kms:CreateAlias'] for k in [KEY_OR, KEY_OA]],
 # --- Secrets Manager <P>/*
 ('allowed', 'secretsmanager:CreateSecret', sec(f'{P}/b-wallet'), [RT, TK]),
 ('implicitDeny', 'secretsmanager:CreateSecret', sec(f'{P}/b-wallet'), [TK]),
 ('implicitDeny', 'secretsmanager:CreateSecret', sec('other/b-wallet'), [RT, TK]),
 ('allowed', 'secretsmanager:TagResource', sec(f'{P}/b-wallet'), [RT, TK]),
 ('allowed', 'secretsmanager:TagResource', sec(f'{P}/b-wallet'), [RT, TK, RES]),
 ('implicitDeny', 'secretsmanager:TagResource', sec(f'{P}/b-x'), [RT, TK, RES_OTHER]),   # named <P>/..., tagged Project=other (I1)
 ('implicitDeny', 'secretsmanager:CreateSecret', sec(f'{P}/b-x'), [RT, TK, RES_OTHER]),
 ('allowed', 'secretsmanager:PutSecretValue', sec(f'{P}/b-wallet'), [RES]),
 ('implicitDeny', 'secretsmanager:PutSecretValue', sec(f'{P}/b-wallet'), []),
 ('implicitDeny', 'secretsmanager:PutSecretValue', sec('other/x'), [RES]),
 ('allowed', 'secretsmanager:DeleteSecret', sec(f'{P}/a-web'), [RES]),
 ('implicitDeny', 'secretsmanager:GetSecretValue', sec(f'{P}/b-wallet'), [RES]),
 ('implicitDeny', 'secretsmanager:PutResourcePolicy', sec(f'{P}/b-wallet'), [RES]),
 ('allowed', 'secretsmanager:DescribeSecret', sec(f'{P}/b-wallet'), []),                 # ReadSecretsOwn: name only (ResourceNotFound)
 ('allowed', 'secretsmanager:DescribeSecret', sec(f'{P}/a-web'), [RES_OTHER]),          # foreign tag still readable (seal.sh refuses it by tag)
 ('implicitDeny', 'secretsmanager:DescribeSecret', sec('other/b-wallet'), []),
 ('implicitDeny', 'secretsmanager:DescribeSecret', f'arn:aws:secretsmanager:us-east-1:{A}:secret:{P}/b-wallet-AbCdEf', []),
 ('allowed', 'secretsmanager:ListSecrets', '*', [RG]),
 ('implicitDeny', 'secretsmanager:ListSecrets', '*', [RG_OTHER]),
 # --- S3 (scheme B only: S3Bucket / S3Releases): one bucket, objects only under releases/
 *[(BW, a, bucket(P), []) for a in ['s3:CreateBucket', 's3:DeleteBucket', 's3:ListBucket', 's3:ListBucketVersions',
    's3:GetBucketTagging', 's3:PutBucketTagging', 's3:PutBucketPolicy', 's3:PutBucketPublicAccessBlock', 's3:PutBucketVersioning',
    's3:GetBucketVersioning']],
 *[(BW, a, bucket(P) + '/releases/wallet/current.json', []) for a in ['s3:GetObject', 's3:PutObject', 's3:DeleteObject',
    's3:DeleteObjectVersion']],
 ('implicitDeny', 's3:PutObject', bucket(P) + '/other/x', []),
 ('implicitDeny', 's3:GetObject', 'arn:aws:s3:::other-bucket/releases/x', []),
 ('implicitDeny', 's3:CreateBucket', 'arn:aws:s3:::other-bucket', []),
 ('implicitDeny', 's3:PutBucketAcl', bucket(P), []),
 ('implicitDeny', 's3:DeleteBucketPolicy', bucket(P), []),
 ('implicitDeny', 's3:PutObjectAcl', bucket(P) + '/releases/x', []),
 # --- SSM / misc read-only
 ('allowed', 'ssm:SendCommand', INST, [RES]),
 ('implicitDeny', 'ssm:SendCommand', INST, []),
 ('implicitDeny', 'ssm:SendCommand', INST, [RES_OTHER]),
 ('allowed', 'ssm:SendCommand', f'arn:aws:ssm:{R}::document/AWS-RunShellScript', []),
 ('implicitDeny', 'ssm:SendCommand', f'arn:aws:ssm:{R}::document/AWS-RunPowerShellScript', []),
 ('implicitDeny', 'ssm:SendCommand', f'arn:aws:ssm:{R}:{A}:document/custom', []),
 ('implicitDeny', 'ssm:StartSession', INST, [RES]),
 ('allowed', 'ssm:GetCommandInvocation', '*', [RG]),
 ('allowed', 'ssm:DescribeInstanceInformation', '*', [RG]),
 ('allowed', 'ssm:GetParameter', f'arn:aws:ssm:{R}::parameter/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64', []),
 ('implicitDeny', 'ssm:GetParameter', f'arn:aws:ssm:{R}:{A}:parameter/secret', []),
 ('allowed', 'tag:GetResources', '*', [RG]),
 ('allowed', 'ec2:DescribeInstances', '*', [RG]),
 ('allowed', 'autoscaling:DescribeAutoScalingGroups', '*', [RG]),
 *[('allowed', a, '*', [RG]) for a in ['ec2:DescribeImages', 'ec2:DescribeInstanceTypeOfferings', 'ec2:DescribeInstanceTypes',
    'ec2:DescribeLaunchTemplateVersions', 'ec2:DescribeLaunchTemplates', 'ec2:DescribeNetworkInterfaces', 'ec2:DescribeRouteTables',
    'ec2:DescribeSecurityGroups', 'ec2:DescribeSnapshots', 'ec2:DescribeSubnets', 'ec2:DescribeTags', 'ec2:DescribeVolumes',
    'ec2:DescribeVpcs', 'autoscaling:DescribeTags', 'autoscaling:DescribeLaunchConfigurations']],
 # ReadRegional: only REGION, only the listed actions
 *[('implicitDeny', a, '*', cx) for a in ['ec2:DescribeInstances', 'tag:GetResources', 'ssm:GetCommandInvocation',
    'ssm:DescribeInstanceInformation', 'autoscaling:DescribeAutoScalingGroups', 'ec2:DescribeImages'] for cx in [[RG_OTHER], []]],
 *[('implicitDeny', a, '*', [RG]) for a in ['ec2:DescribeKeyPairs', 'ec2:DescribeInstanceAttribute', 'ec2:DescribeAddresses',
    'ssm:DescribeParameters', 'ssm:ListCommands', 'secretsmanager:BatchGetSecretValue']],
 # name / ARN scoping of the write statements (resources of another region / account / name)
 *[('implicitDeny', a, asg('other-asg'), cx) for a, cx in [('autoscaling:UpdateAutoScalingGroup', [RES, RG, LTV]),
    ('autoscaling:DeleteAutoScalingGroup', [RES, RG]), ('autoscaling:TerminateInstanceInAutoScalingGroup', [RES, RG])]],
 ('implicitDeny', 'autoscaling:UpdateAutoScalingGroup', f'arn:aws:autoscaling:us-east-1:{A}:autoScalingGroup:11111111-2222-3333-4444-5555555555aa:autoScalingGroupName/{P}-b-prod', [RES, RG, LTV]),
 *[('implicitDeny', a, r, [RES, RG]) for a, r in [
    ('ec2:TerminateInstances', f'arn:aws:ec2:{R}:{OA_ID}:instance/i-xxxxxxxxxxxxxxxxx'),
    ('ec2:TerminateInstances', f'arn:aws:ec2:us-east-1:{A}:instance/i-xxxxxxxxxxxxxxxxx'),
    ('ec2:DeregisterImage', 'arn:aws:ec2:us-east-1::image/ami-1'), ('ec2:DeleteSnapshot', 'arn:aws:ec2:us-east-1::snapshot/snap-1'),
    ('ec2:DeleteVolume', f'arn:aws:ec2:us-east-1:{A}:volume/vol-1'), ('ec2:StopInstances', ec2('elastic-ip/eipalloc-1'))]],
 *[('implicitDeny', 'ec2:CreateTags', r, [RT, TK2, CA('RunInstances')]) for r in [ec2g('snapshot/snap-1'), ec2g('image/ami-1'),
    ec2('key-pair/k'), ec2('elastic-ip/eipalloc-1'), f'arn:aws:ec2:us-east-1:{A}:instance/i-xxxxxxxxxxxxxxxxx']],   # Ec2TagOnCreate: 5 types, REGION
 ('implicitDeny', 'sts:AssumeRole', IB, []),
]

# cross-prefix: every write action of the ops policy against the resources of prefix x. ctx(x) = contexts that make x's
# resource look like x's own (its tag) - for name-scoped statements a second case uses OUR tags on x's names.
def cross(x, ours=P):
    T, Rx = RTg(x), RESg(x)
    pbx = PBg(x)
    rows = [
     ('ec2:RunInstances', ec2('instance/*'), [T, TK2, IMDS, IT(TYPES[0])]),
     ('ec2:RunInstances', ec2('security-group/sg-1'), [Rx]), ('ec2:RunInstances', ec2('launch-template/lt-1'), [Rx]),
     ('ec2:RunInstances', ec2g('snapshot/snap-1'), [Rx]),
     ('ec2:CreateLaunchTemplate', ec2('launch-template/*'), [T, TK2]), ('ec2:CreateSecurityGroup', ec2('security-group/*'), [T, TK2]),
     ('ec2:CreateTags', INST, [T, TK2, CA('RunInstances')]),
     *[(a, r, [Rx, RG]) for a, r in [('ec2:StartInstances', INST), ('ec2:StopInstances', INST), ('ec2:TerminateInstances', INST),
        ('ec2:GetConsoleOutput', INST), ('ec2:DeleteVolume', ec2('volume/vol-1')), ('ec2:DeregisterImage', ec2g('image/ami-1')),
        ('ec2:DeleteSnapshot', ec2g('snapshot/snap-1')), ('ec2:CreateLaunchTemplateVersion', ec2('launch-template/lt-1')),
        ('ec2:ModifyLaunchTemplate', ec2('launch-template/lt-1')), ('ec2:DeleteLaunchTemplate', ec2('launch-template/lt-1')),
        ('ec2:DeleteSecurityGroup', ec2('security-group/sg-1'))]],
     ('autoscaling:CreateAutoScalingGroup', asg(f'{x}-b-prod'), [T, TK2, LTV]),
     ('autoscaling:CreateAutoScalingGroup', asg(f'{x}-b-prod'), [RT, TK2, LTV]),            # x's name with our tag
     ('autoscaling:UpdateAutoScalingGroup', asg(f'{x}-b-prod'), [Rx, RG, LTV]),
     ('ec2:RunInstances', ec2('network-interface/*'), [T, TK2, SN(SUBNETS[0])]),
     ('autoscaling:CreateOrUpdateTags', asg(f'{x}-b-prod'), [RT, TK2, Rx]),
     ('autoscaling:CreateOrUpdateTags', asg(f'{x}-b-prod'), [RT, TK2]),
     *[(a, asg(f'{x}-b-prod'), [Rx, RG]) for a in ['autoscaling:UpdateAutoScalingGroup', 'autoscaling:DeleteAutoScalingGroup',
        'autoscaling:StartInstanceRefresh', 'autoscaling:TerminateInstanceInAutoScalingGroup']],
     *[('iam:CreateRole', role(x, n), [pbx, T, TK]) for n in ['builder-role', 'b-role', 'p2-node-role', 'p2-builder-role']],
     ('iam:CreateRole', role(x, 'b-role'), [PB, RT, TK]),                                # x's name, our boundary + tag
     ('iam:TagRole', role(x, 'b-role'), [RT, TK]),
     ('iam:CreateInstanceProfile', prof(x, 'b-role'), [RT, TK]),
     *[(a, role(x, 'b-role'), [Rx, pbx]) for a in ['iam:PutRolePolicy', 'iam:DeleteRolePolicy', 'iam:DetachRolePolicy']],
     ('iam:PutRolePolicy', role(x, 'p2-node-role'), [RES, PB]),
     ('iam:AttachRolePolicy', role(x, 'b-lab-role'), [Rx, pbx, SSMCORE]),
     ('iam:AttachRolePolicy', role(x, 'b-lab-role'), [RES, PB, SSMCORE]),
     *[(a, role(x, 'b-role'), [Rx]) for a in ['iam:DeleteRole']],
     *[(a, prof(x, 'b-role'), [Rx]) for a in ['iam:AddRoleToInstanceProfile', 'iam:RemoveRoleFromInstanceProfile', 'iam:DeleteInstanceProfile']],
     ('iam:PassRole', role(x, 'b-role'), [c('iam:PassedToService', 'ec2.amazonaws.com')]),
     ('iam:PassRole', role(x, 'p2-node-role'), [c('iam:PassedToService', 'ec2.amazonaws.com')]),
     ('iam:CreatePolicyVersion', f'arn:aws:iam::{A}:policy/{x}-boundary', []),
     ('kms:CreateKey', '*', [T, TK, RG]),
     *[(a, KEY, [Rx, RG]) for a in ['kms:PutKeyPolicy', 'kms:ScheduleKeyDeletion', 'kms:CreateAlias', 'kms:DeleteAlias',
        'kms:Sign', 'kms:Encrypt', 'kms:Decrypt']],
     ('kms:CreateAlias', kalias(x, 'sign'), []), ('kms:DeleteAlias', kalias(x, 'b-release'), []),
     ('secretsmanager:CreateSecret', sec(f'{x}/b-wallet'), [RT, TK]), ('secretsmanager:CreateSecret', sec(f'{x}/p2-wallet'), [T, TK]),
     ('secretsmanager:TagResource', sec(f'{x}/b-wallet'), [RT, TK]),
     *[(a, sec(f'{x}/b-wallet'), [Rx]) for a in ['secretsmanager:PutSecretValue', 'secretsmanager:DeleteSecret', 'secretsmanager:GetSecretValue']],
     ('secretsmanager:PutSecretValue', sec(f'{x}/b-wallet'), [RES]),
     *[(a, bucket(x), []) for a in ['s3:CreateBucket', 's3:DeleteBucket', 's3:PutBucketTagging', 's3:PutBucketPolicy',
        's3:PutBucketPublicAccessBlock', 's3:PutBucketVersioning']],
     *[(a, bucket(x) + '/releases/wallet/current.json', []) for a in ['s3:PutObject', 's3:DeleteObject', 's3:DeleteObjectVersion', 's3:GetObject']],
     ('ssm:SendCommand', INST, [Rx]),
     ('ecr:PutImage', f'arn:aws:ecr:{R}:{A}:repository/{x}-demo', []),
     ('eks:CreateNodegroup', f'arn:aws:eks:{R}:{A}:cluster/eks', [T, TK]),
    ]
    rows += [('kms:TagResource', KEY, [T, TK, RG, Rx]), ('kms:TagResource', KEY, [RT, TK, RG, Rx]),   # x's key: x's / our tag
             ('kms:TagResource', '*', [T, TK, RG, Rx]), ('kms:UntagResource', KEY, [TK, Rx])]
    return [('implicitDeny', a, r, cx) for a, r, cx in rows]
for x in OTHERS: tests += cross(x)
for x in OTHERS:
    tests += [('implicitDeny', a, KEY, [RESg(x)]) for a in ['kms:DescribeKey', 'kms:GetKeyPolicy', 'kms:ListResourceTags']]
    tests += [('implicitDeny', 'kms:DescribeKey', KEY, [RA(f'alias/{x}-{n}')]) for n in ['sign', 'b-release']]
    tests += [('implicitDeny', a, role(x, n), []) for a in ['iam:GetRole', 'iam:ListRoleTags', 'iam:GetRolePolicy']
              for n in ['builder-role', 'b-role', 'p2-node-role']]
    tests += [('implicitDeny', a, prof(x, 'b-role'), []) for a in ['iam:GetInstanceProfile', 'iam:ListInstanceProfileTags']]
    tests += [('implicitDeny', 'iam:GetPolicy', f'arn:aws:iam::{A}:policy/{x}-boundary', [])]
    tests += [('implicitDeny', 'secretsmanager:DescribeSecret', sec(f'{x}/b-wallet'), [])]

# ------------------------------------------------------------------------------------------------ boundary alone
OTH = role(P, 'other-role'); NOP = []
btests = [
 *[('allowed', 'ssm:UpdateInstanceInformation', '*', [PR(r), RG]) for r in [B_ROLE, IA, IAL, IB, IBL]],   # effective only with the SSM policy attached
 ('allowed', 'ssmmessages:OpenDataChannel', '*', [PR(IBL), RG]),
 ('allowed', 'ec2messages:GetMessages', '*', [BL, RG]),
 ('implicitDeny', 'ssm:UpdateInstanceInformation', '*', [PR(OTH), RG]),
 ('implicitDeny', 'ssm:UpdateInstanceInformation', '*', [RG]),
 ('implicitDeny', 'ssm:UpdateInstanceInformation', '*', [PR(role('nitrotpmpoc', 'p2-builder-role')), RG]),
 ('implicitDeny', 'ssm:UpdateInstanceInformation', '*', [BL, RG_OTHER]),                 # SsmManagedInstance: REGION only
 ('implicitDeny', 'ssmmessages:OpenDataChannel', '*', [PR(IBL), RG_OTHER]),
 ('implicitDeny', 'ssm:UpdateInstanceInformation', '*', [BL]),
 ('implicitDeny', 'ssm:GetParameter', '*', [BL]),
 ('implicitDeny', 'ssm:SendCommand', INST, [PR(IBL)]),
 # instance roles: own scheme only
 (BW, 'secretsmanager:GetSecretValue', sec(f'{P}/b-wallet'), [PR(IB)]),                 # InstBSecrets (scheme B)
 (BW, 'secretsmanager:GetSecretValue', sec(f'{P}/b-trade-svc.datasource.credential'), [PR(IBL)]),
 (AW, 'secretsmanager:GetSecretValue', sec(f'{P}/a-wallet'), [PR(IA)]),                 # InstASecrets (scheme A)
 (AW, 'secretsmanager:GetSecretValue', sec(f'{P}/a-wallet'), [PR(IAL)]),
 ('implicitDeny', 'secretsmanager:GetSecretValue', sec(f'{P}/a-wallet'), [PR(IB)]),       # other scheme's secret
 ('implicitDeny', 'secretsmanager:GetSecretValue', sec(f'{P}/b-wallet'), [PR(IAL)]),
 ('implicitDeny', 'secretsmanager:GetSecretValue', sec(f'{P}/b-wallet'), [BL]),           # build host never reads secrets
 ('implicitDeny', 'secretsmanager:GetSecretValue', sec(f'{P}/b-wallet'), [PR(OTH)]),
 *[('implicitDeny', 'secretsmanager:GetSecretValue', sec(f'{x}/b-wallet'), [PR(IB)]) for x in OTHERS],
 ('implicitDeny', 'secretsmanager:GetSecretValue', sec('nitrotpmpoc/p2-wallet'), [PR(IB)]),
 ('implicitDeny', 'secretsmanager:PutSecretValue', sec(f'{P}/b-wallet'), [PR(IB)]),
 (BW, 'kms:Decrypt', KEY, [RES, ALIAS('b-release'), PR(IB)]),                          # InstBDecrypt (scheme B)
 (BW, 'kms:Decrypt', KEY, [RES, ALIAS('b-release'), PR(IBL)]),
 (AW, 'kms:Decrypt', KEY_A, [RES, ALIAS('a-release'), PR(IA)]),                         # InstADecrypt (scheme A)
 ('implicitDeny', 'kms:Decrypt', KEY_A, [RES, ALIAS('a-release'), PR(IB)]),             # other scheme's key
 ('implicitDeny', 'kms:Decrypt', KEY, [RES, ALIAS('b-release'), PR(IA)]),
 ('implicitDeny', 'kms:Decrypt', KEY, [RES, ALIAS('sign'), PR(IB)]),
 ('implicitDeny', 'kms:Decrypt', KEY, [RES, PR(IB)]),                                    # no alias
 ('implicitDeny', 'kms:Decrypt', KEY, [ALIAS('b-release'), PR(IB)]),                     # untagged
 ('implicitDeny', 'kms:Decrypt', KEY, [RES, ALIAS('b-release'), BL]),                    # build host never decrypts
 ('implicitDeny', 'kms:Decrypt', KEY, [RES, ALIAS('b-release'), PR(OTH)]),
 *[('implicitDeny', 'kms:Decrypt', KEY, [RESg(x), ALIAS('b-release', x), PR(IB)]) for x in OTHERS],
 *[('implicitDeny', a, KEY, [RES, ALIAS('b-release'), PR(IB)]) for a in ['kms:Encrypt', 'kms:Sign', 'kms:ReEncryptFrom', 'kms:CreateGrant']],
 (BW, 's3:GetObject', bucket(P) + '/releases/wallet/current.json', [PR(IB)]),           # InstBReleases (scheme B)
 (BW, 's3:GetObject', bucket(P) + '/releases/wallet/current.json', [PR(IBL)]),
 ('implicitDeny', 's3:GetObject', bucket(P) + '/releases/wallet/current.json', [PR(IA)]),  # scheme A has no bucket access
 ('implicitDeny', 's3:GetObject', bucket(P) + '/releases/wallet/current.json', [BL]),
 ('implicitDeny', 's3:GetObject', bucket(P) + '/other/x', [PR(IB)]),
 *[('implicitDeny', 's3:GetObject', bucket(x) + '/releases/wallet/current.json', [PR(IB)]) for x in OTHERS],
 ('implicitDeny', 's3:PutObject', bucket(P) + '/releases/wallet/current.json', [PR(IB)]),
 ('implicitDeny', 's3:ListBucket', bucket(P), [PR(IB)]),
 ('implicitDeny', 'ec2:DescribeInstances', '*', [PR(IB)]),
 ('implicitDeny', 'iam:CreateRole', IB, [PR(IB)]),
 ('implicitDeny', 'iam:PassRole', IB, [PR(IB)]),
 ('implicitDeny', 'sts:AssumeRole', IB, [PR(IB)]),
 # build host: EBS / AMI only, source and new resource of one call checked separately
 ('allowed', 'ec2:DescribeVolumes', '*', [BL, RG]), ('allowed', 'ec2:DescribeSnapshots', '*', [BL, RG]), ('allowed', 'ec2:DescribeImages', '*', [BL, RG]),
 ('implicitDeny', 'ec2:DescribeVolumes', '*', [PR(IB), RG]),
 ('implicitDeny', 'ec2:DescribeVolumes', '*', [BL, RG_OTHER]),                           # BuilderDescribe: REGION only
 ('implicitDeny', 'ec2:DescribeImages', '*', [BL]),
 ('allowed', 'ec2:CreateVolume', ec2('volume/*'), [RT, TK2, BL]),
 ('implicitDeny', 'ec2:CreateVolume', ec2('volume/*'), [BL]),
 ('implicitDeny', 'ec2:CreateVolume', ec2('volume/*'), [RES, BL]),
 ('implicitDeny', 'ec2:CreateVolume', ec2('volume/*'), [RT, TKX, BL]),
 ('implicitDeny', 'ec2:CreateVolume', ec2('volume/*'), [RT, TK2, PR(IB)]),
 ('allowed', 'ec2:CreateVolume', ec2g('snapshot/snap-1'), [RES, BL]),
 ('implicitDeny', 'ec2:CreateVolume', ec2g('snapshot/snap-1'), [RT, TK2, BL]),
 ('allowed', 'ec2:AttachVolume', ec2('volume/vol-1'), [RES, BL]),
 ('allowed', 'ec2:AttachVolume', INST, [RES, BL]),
 ('implicitDeny', 'ec2:AttachVolume', ec2('volume/vol-1'), [BL]),
 ('implicitDeny', 'ec2:AttachVolume', ec2('volume/vol-1'), [RES_OTHER, BL]),
 ('implicitDeny', 'ec2:AttachVolume', ec2('volume/vol-1'), [RES, PR(IB)]),
 ('allowed', 'ec2:DetachVolume', ec2('volume/vol-1'), [RES, BL]),
 ('allowed', 'ec2:DeleteVolume', ec2('volume/vol-1'), [RES, BL]),
 ('implicitDeny', 'ec2:DeleteVolume', ec2('volume/vol-1'), [BL]),
 ('allowed', 'ec2:CreateSnapshot', ec2('volume/vol-1'), [RES, BL]),
 ('implicitDeny', 'ec2:CreateSnapshot', ec2('volume/vol-1'), [RT, TK2, BL]),
 ('allowed', 'ec2:CreateSnapshot', ec2g('snapshot/*'), [RT, TK2, BL]),
 ('implicitDeny', 'ec2:CreateSnapshot', ec2g('snapshot/*'), [RES, BL]),
 ('allowed', 'ec2:RegisterImage', ec2g('image/*'), [RT, TK2, BL]),
 ('implicitDeny', 'ec2:RegisterImage', ec2g('image/*'), [BL]),
 ('allowed', 'ec2:RegisterImage', ec2g('snapshot/snap-1'), [RES, BL]),
 ('implicitDeny', 'ec2:RegisterImage', ec2g('snapshot/snap-1'), [RT, TK2, BL]),
 ('implicitDeny', 'ec2:RegisterImage', ec2g('image/*'), [RT, TK2, PR(IB)]),
 ('allowed', 'ec2:CreateTags', ec2('volume/vol-1'), [RT, CA('CreateVolume'), BL]),
 ('allowed', 'ec2:CreateTags', ec2g('image/ami-1'), [RT, CA('RegisterImage'), BL]),
 ('implicitDeny', 'ec2:CreateTags', ec2('volume/vol-1'), [RT, BL]),
 ('implicitDeny', 'ec2:CreateTags', INST, [RT, CA('RunInstances'), BL]),
 ('implicitDeny', 'ec2:DeregisterImage', ec2g('image/ami-1'), [RES, BL]),
 ('implicitDeny', 'ec2:RunInstances', ec2('instance/*'), [RT, TK2, BL]),
 ('implicitDeny', 'ec2:CreateVolume', ec2('volume/*'), [RTg('nitrotpmpoc'), TK2, PR(role('nitrotpmpoc', 'p2-builder-role'))]),
]

# ------------------------------------------------------------------------------------------------ builder: inline + boundary
src = open(os.path.join(ROOT, 'infra', '10-builder.sh')).read()
m = re.search(r"<<'JSON'\n(.*?)\nJSON\n", src, re.S)
bldpol = m.group(1).replace('__P__', P).replace('__R__', R).replace('__A__', A) if m else '{}'
json.loads(bldpol)
bldtests = [
 ('allowed', 'ec2:CreateVolume', ec2('volume/*'), [RT, TK2, BL]),
 ('allowed', 'ec2:AttachVolume', ec2('volume/vol-1'), [RES, BL]), ('allowed', 'ec2:AttachVolume', INST, [RES, BL]),
 ('allowed', 'ec2:DetachVolume', ec2('volume/vol-1'), [RES, BL]), ('allowed', 'ec2:DetachVolume', INST, [RES, BL]),
 ('allowed', 'ec2:DeleteVolume', ec2('volume/vol-1'), [RES, BL]),
 ('allowed', 'ec2:CreateSnapshot', ec2('volume/vol-1'), [RES, BL]), ('allowed', 'ec2:CreateSnapshot', ec2g('snapshot/*'), [RT, TK2, BL]),
 ('allowed', 'ec2:RegisterImage', ec2g('image/*'), [RT, TK2, BL]), ('allowed', 'ec2:RegisterImage', ec2g('snapshot/snap-1'), [RES, BL]),
 ('allowed', 'ec2:CreateTags', ec2g('snapshot/snap-1'), [RT, CA('CreateSnapshot'), BL]),
 ('allowed', 'ec2:DescribeSnapshots', '*', [BL, RG]),
 ('allowed', 'ec2:DescribeVolumes', '*', [BL, RG]), ('allowed', 'ec2:DescribeImages', '*', [BL, RG]),
 ('implicitDeny', 'ec2:DescribeSnapshots', '*', [BL, RG_OTHER]),                          # inline Describe + boundary: REGION only
 ('implicitDeny', 'ec2:RegisterImage', ec2g('snapshot/snap-1'), [BL]),                  # untagged snapshot (the old inline policy had "*")
 ('implicitDeny', 'ec2:RegisterImage', ec2g('image/*'), [BL]),
 ('implicitDeny', 'ec2:CreateVolume', ec2('volume/*'), [BL]),
 ('implicitDeny', 'ec2:CreateVolume', ec2g('snapshot/snap-1'), [BL]),
 ('implicitDeny', 'ec2:DeleteVolume', ec2('volume/vol-1'), [BL]),
 ('implicitDeny', 'ec2:CreateTags', INST, [RT, CA('RunInstances'), BL]),
 ('implicitDeny', 'secretsmanager:GetSecretValue', sec(f'{P}/b-wallet'), [BL]),
 ('implicitDeny', 'kms:Decrypt', KEY, [RES, ALIAS('b-release'), BL]),
 ('implicitDeny', 's3:GetObject', bucket(P) + '/releases/wallet/current.json', [BL]),
 ('implicitDeny', 'ssm:SendCommand', INST, [RES, BL]),
 ('implicitDeny', 'ec2:TerminateInstances', INST, [RES, BL]),
]

# ------------------------------------------------------------------------------------------------ instance: inline (infra/40-iam.sh) + boundary
def inst_pol(s, key):
    st = [{'Sid': 'ReadSchemeSecrets', 'Effect': 'Allow', 'Action': 'secretsmanager:GetSecretValue',
           'Resource': f'arn:aws:secretsmanager:{R}:{A}:secret:{P}/{s}-*'},
          {'Sid': 'DecryptReleaseKey', 'Effect': 'Allow', 'Action': 'kms:Decrypt', 'Resource': key}]
    if s == 'b': st.append({'Sid': 'GetReleases', 'Effect': 'Allow', 'Action': 's3:GetObject', 'Resource': f'{bucket(P)}/releases/*'})
    return json.dumps({'Version': '2012-10-17', 'Statement': st})
ipol_b = inst_pol('b', KEY); ipol_a = inst_pol('a', KEY_A)
itests_b = [
 (BW, 'secretsmanager:GetSecretValue', sec(f'{P}/b-wallet'), [PR(IB)]),                 # scheme B instance: allowed only with the B boundary
 (BW, 'kms:Decrypt', KEY, [RES, ALIAS('b-release'), PR(IB)]),
 (BW, 's3:GetObject', bucket(P) + '/releases/web/web-1.0.0.tar.gz', [PR(IB)]),
 (BW, 'kms:Decrypt', KEY, [RES, ALIAS('b-release'), PR(IBL)]),
 ('implicitDeny', 'kms:Decrypt', KEY, [RES, PR(IB)]),
 ('implicitDeny', 'kms:Decrypt', KEY_A, [RES, ALIAS('a-release'), PR(IB)]),
 ('implicitDeny', 'secretsmanager:GetSecretValue', sec(f'{P}/a-wallet'), [PR(IB)]),
 ('implicitDeny', 's3:PutObject', bucket(P) + '/releases/web/current.json', [PR(IB)]),
 ('implicitDeny', 'secretsmanager:GetSecretValue', sec(f'{P}/b-wallet'), [PR(OTH)]),   # same inline policy on a role outside the boundary's names
]
itests_a = [
 (AW, 'secretsmanager:GetSecretValue', sec(f'{P}/a-wallet'), [PR(IA)]),                 # scheme A instance: allowed only with the A boundary
 (AW, 'kms:Decrypt', KEY_A, [RES, ALIAS('a-release'), PR(IA)]),
 ('implicitDeny', 's3:GetObject', bucket(P) + '/releases/web/web-1.0.0.tar.gz', [PR(IA)]),
 ('implicitDeny', 'kms:Decrypt', KEY, [RES, ALIAS('b-release'), PR(IA)]),
 ('implicitDeny', 'secretsmanager:GetSecretValue', sec(f'{P}/b-wallet'), [PR(IA)]),
]

# ------------------------------------------------------------------------------------------------ EKS sample ops policy vs our resources
ED = os.path.join(ROOT, '..', 'eks-sample', 'lp', 'policy', 'rendered')
epols = load_ops(ED, 'nitrotpmpoc') if os.path.isdir(ED) else []
# the same cross-prefix rows with x = our prefix: the EKS policy must not write anything of ours
etests = cross(P) if epols else []

def run(label, polist, cases, boundary=None, tag='BAD '):
    def one(case):
        want, act, res, cx = case
        kw = dict(PolicyInputList=polist, ActionNames=[act], ResourceArns=[res])
        if boundary: kw['PermissionsBoundaryPolicyInputList'] = [boundary]
        if cx: kw['ContextEntries'] = [ctx_entry(e) for e in cx]
        try:
            got = IAM.simulate_custom_policy(**kw)['EvaluationResults'][0]['EvalDecision']
        except Exception as e:   # anything else is printed and counted as BAD, never hidden
            got = f'{type(e).__name__}: {e}'.replace('\n', ' ')[:120]
        return case, got
    bad = 0
    with ThreadPoolExecutor(16) as ex:
        for (want, act, res, cx), got in ex.map(one, cases):
            ok = got == want or (label == 'eks' and want == 'implicitDeny' and got == 'explicitDeny')
            bad += 0 if ok else 1
            print(('OK  ' if ok else tag) + f'[{label}] {act} {res.split(":", 5)[-1][:70]} -> {got} (want {want})')
    return bad

# union: our positive cases with the other EC2 prefix's (and the EKS sample's) rendered ops policies on the same role
OTHER_EC2 = OTHERS[1]
opols = load_ops(D, OTHER_EC2)
utests = [t for t in tests if t[0] == 'allowed']

# static: scheme A renders no S3 action and no sign-key alias at all; scheme B has both (lp/policy/README.md)
def acts(doc): return [a for st in json.loads(doc)['Statement'] for a in ([st['Action']] if isinstance(st['Action'], str) else st['Action'])]
s3n = sum(a.startswith('s3:') for d in pols + [bpol] for a in acts(d))
signn = sum(f'alias/{P}-sign' in d for d in pols)
sbad = int((s3n == 0) != (SCHEME == 'a')) + int((signn == 0) != (SCHEME == 'a'))
print(('OK  ' if not sbad else 'BAD ') + f'[static] scheme {SCHEME}: {s3n} s3: action(s), {signn} part(s) naming alias/{P}-sign (want {"0, 0" if SCHEME == "a" else ">0, >0"})')
bad = sbad + run('ops', pols, tests) + run('boundary', [bpol], btests) \
    + run('instance', [ipol_b], itests_b, boundary=bpol) + run('instance', [ipol_a], itests_a, boundary=bpol) \
    + run('builder', [bldpol], bldtests, boundary=bpol)
summary = f'scheme {SCHEME} cases: ops {len(tests)} boundary {len(btests)} instance {len(itests_b) + len(itests_a)} builder {len(bldtests)}'
if epols:
    bad += run('eks', epols, etests); summary += f' eks {len(etests)}'
if opols:
    bad += run('union', pols + opols, utests); summary += f' union {len(utests)} (with {OTHER_EC2})'
conf = run('union-eks', pols + opols + epols, utests, tag='CONFLICT ') if epols else 0
if epols: summary += f' union-eks {len(utests)} eks-conflicts {conf}'
print(f'{summary} bad {bad}')
sys.exit(1 if bad else 0)
