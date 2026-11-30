# 选做 O4：enrolld 的镜像。enrolld 是静态链接的 Go 程序（CGO_ENABLED=0），不需要基础镜像，构建时也不用联网：
#   docker build -f deploy/k8s/Dockerfile -t lab3/enrolld:v1 bin/
FROM scratch
COPY enrolld /enrolld
ENTRYPOINT ["/enrolld"]
