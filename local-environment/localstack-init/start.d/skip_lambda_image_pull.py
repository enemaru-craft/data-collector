# LocalStack 起動時に読み込まれるフック（start.sh がコンテナにマウントする）
#
# LocalStack は Lambda を作るたびに、実行用イメージ（public.ecr.aws/lambda/provided:al2023）を
# ローカルにあっても docker pull しようとする。ネットがないと pull が終わらない／失敗して、
# Lambda が Pending のまま止まるか Failed になる。
# イメージがすでにローカルにあるなら pull しないようにする（ない場合は今まで通り pull する）。
import logging

from localstack.services.lambda_.invocation import docker_runtime_executor as executor

LOG = logging.getLogger("procon36.offline")
_original = executor._ensure_runtime_image_present


def _ensure_runtime_image_present(image, platform):
    try:
        executor.CONTAINER_CLIENT.inspect_image(image, pull=False)
    except Exception:
        _original(image, platform)
        return
    executor.PULLED_IMAGES.add((image, platform))
    LOG.info("procon36: %s はローカルにあるので pull しません", image)


executor._ensure_runtime_image_present = _ensure_runtime_image_present
