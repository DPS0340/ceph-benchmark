# ceph-drift 결과 공유 부탁

Ceph 설정 어긋남을 연구하고 있습니다. 운영 중인 클러스터에서 `ceph-drift`를 한 번 돌리고 결과를 보내 주시면 연구에 큰 도움이 됩니다.

## 무엇을 알고 싶은가

Ceph에는 설정값이 여러 곳에 있습니다. 운영자는 mon 설정 데이터베이스에 값을 넣습니다(`ceph config set`). 그런데 실행 중인 OSD는 다른 곳의 값을 쓰기도 합니다. 예를 들면 로컬 `ceph.conf`, Rook의 `rook-config-override` ConfigMap, `ceph tell`로 바꾼 값, mClock이 정한 값입니다.

시험 클러스터 하나에서 이런 어긋남을 여러 가지 찾았습니다. 그중 하나는 지운 복구 상한이 OSD 안에 남는 버그였습니다([트래커 84391](https://tracker.ceph.com/issues/84391)). 다른 클러스터에서도 이런 어긋남이 흔한지 알고 싶습니다.

## 클러스터에 하는 일

`ceph-drift`는 읽기만 합니다. 설정을 바꾸지 않고, OSD를 재시작하지 않습니다. 다음 명령만 실행합니다.

- `ceph config dump`
- `ceph osd ls`, `ceph versions`
- OSD마다 `ceph config show osd.N`
- OSD마다 `ceph tell osd.N dump_op_pq_state` (`-no-pq`를 주면 실행하지 않습니다)

OSD가 수백 개이면 명령도 수백 번 실행합니다. 걱정되면 한가한 시간에 돌려 주세요.

## 실행 방법

1. Go 1.22 이상이 있는 컴퓨터에서 바이너리를 만듭니다.

   ```
   git clone https://github.com/DPS0340/ceph-benchmark
   cd ceph-benchmark/tools/ceph-drift
   CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -o ceph-drift .
   ```

2. `ceph` 명령을 쓸 수 있는 호스트로 바이너리를 복사합니다. Rook을 쓰면 툴박스 파드에 복사합니다.

   ```
   kubectl -n rook-ceph cp ceph-drift <툴박스 파드 이름>:/tmp/ceph-drift
   ```

3. 실행해서 결과를 파일로 저장합니다.

   ```
   ./ceph-drift -json > drift.json
   ./ceph-drift > drift.txt
   ```

종료 코드가 1이나 2여도 정상입니다. 1은 경고, 2는 오류를 찾았다는 뜻입니다. 3이면 명령 하나가 실패한 것입니다. 그때는 `drift.txt`의 마지막 줄을 함께 보내 주세요.

## 보내기 전에 확인할 것

`drift.json`에는 설정 이름과 값만 들어 있습니다. 그래도 값 안에 주소나 이름이 있을 수 있습니다. 예를 들면 `mon_host`, `public_network`, `cluster_network` 같은 항목입니다. 보내기 전에 파일을 열어 보고, 감추고 싶은 값은 `x.x.x.x`처럼 바꿔 주세요. 설정 이름과 검사 이름은 그대로 두어야 분석할 수 있습니다.

`-save` 옵션은 쓰지 마세요. 이 옵션은 `ceph` 명령의 원래 출력을 저장하는데, 여기에는 호스트 이름과 주소가 많이 들어 있습니다.

## 보내 줄 것

아래 내용을 optional.int@kakao.com으로 보내 주세요.

- `drift.json`
- 다음 질문의 답 (모르면 비워 두세요)
  - Ceph 버전 (`ceph versions`의 OSD 줄)
  - 배포 방식: Rook, cephadm, 패키지 설치, 그 밖의 방식
  - OSD 수와 드라이브 종류 (HDD, SSD, NVMe)
  - mClock 프로파일 (`ceph config get osd osd_mclock_profile`)
  - 최근 1년 안에 복구나 QoS 설정을 바꾼 적이 있는지
  - 실행할 때 백필이나 복구가 진행 중이었는지

## 결과를 어떻게 쓰는가

결과는 클러스터별로 익명 처리해서 논문과 블로그에 씁니다. 예를 들면 "클러스터 B, Ceph 19.2, Rook, OSD 24개" 같은 형식입니다. 회사 이름, 호스트 이름, 주소는 쓰지 않습니다. 원하시면 감사의 글에 이름을 넣겠습니다. 이름을 넣지 않기를 원하면 넣지 않습니다.

이 연구와 도구는 [ceph-benchmark 저장소](https://github.com/DPS0340/ceph-benchmark)에 공개되어 있습니다.
