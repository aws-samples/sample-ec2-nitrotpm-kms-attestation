# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
# keyd/keyd/errors.py
class KeydError(Exception):
    def __init__(self, code: str, status: int, detail: str = ""):
        super().__init__(f"{code}: {detail}" if detail else code)
        self.code, self.status, self.detail = code, status, detail
