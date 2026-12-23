# GCP server image

The multi-agent CARLA/Redis server runs on a GCP GPU VM created from a custom
image in the `ub-carla-server` family. That image contains Ubuntu 22.04, the
NVIDIA driver, Docker with the NVIDIA container toolkit, and a checkout of this
repository in `/opt/UB-DigitalTwin` with the CARLA build and Docker images
already built. Deploy it with:

```bash
./scripts/deploy_gcp_carla_server.sh            # see --help for options
```

Rebuild the image when the CARLA build, the driver, or the Docker images change.
It takes about an hour, most of it downloading CARLA. You need an authenticated
`gcloud` CLI and a GitHub SSH key with access to `ub-cavas/UB-MR` loaded in your
local agent (`ssh-add -l`).

## 1. Create a build VM

Any region works, because the VM is deleted after the image is made:

```bash
./scripts/deploy_gcp_carla_server.sh --name carla-build \
  --image-family ubuntu-2204-lts --image-project ubuntu-os-cloud --zone-prefix ""
```

Ignore the server start steps the script prints for this VM. Note its zone, then
connect with agent forwarding:

```bash
gcloud compute ssh carla-build --zone=ZONE --tunnel-through-iap -- -A
```

## 2. Install the driver, Docker and the NVIDIA toolkit

```bash
sudo apt-get update
sudo apt-get install -y ubuntu-drivers-common git tmux python3 curl
sudo ubuntu-drivers install
sudo reboot
```

Reconnect (with `-A`), then:

```bash
nvidia-smi
curl -fsSL https://get.docker.com | sudo sh
curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey \
  | sudo gpg --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
curl -s -L https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list \
  | sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' \
  | sudo tee /etc/apt/sources.list.d/nvidia-container-toolkit.list
sudo apt-get update && sudo apt-get install -y nvidia-container-toolkit
sudo nvidia-ctk runtime configure --runtime=docker
sudo systemctl restart docker
sudo docker run --rm --runtime=nvidia --gpus all ubuntu:22.04 nvidia-smi
```

## 3. Clone the repository and install CARLA

The checkout is owned by root so every operator updates it the same way, with
`sudo` and their forwarded GitHub key:

```bash
export GIT_SSH_COMMAND='ssh -o StrictHostKeyChecking=accept-new'
sudo mkdir -p /opt/UB-DigitalTwin
sudo git config --global --add safe.directory /opt/UB-DigitalTwin
sudo --preserve-env=SSH_AUTH_SOCK,GIT_SSH_COMMAND \
  git clone git@github.com:ub-cavas/UB-DigitalTwin.git /opt/UB-DigitalTwin
cd /opt/UB-DigitalTwin
sudo --preserve-env=SSH_AUTH_SOCK,GIT_SSH_COMMAND git submodule update --init UB-MR
sudo bash scripts/install_ub_carla.sh v1.1.0
```

## 4. Test the server

This also builds the Docker images into the image:

```bash
tmux new -s carla
sudo UB_REDIS_PASSWORD=test bash launch/launch_carla_redis_server.sh
```

Wait until `map-loader` exits with code 0 and the traffic publisher logs
`Respawned ... vehicles`. Optionally connect a UB-MR client as described in
[server and client setup](../CARLA/SERVER_CLIENT_SETUP.md). Then press Ctrl+C,
exit tmux, and clean up:

```bash
sudo apt-get clean
sudo rm -rf /tmp/*
rm -f ~/.bash_history
exit
```

## 5. Create the image

Use the next unused version number. `--storage-location=us` keeps the image in
the US wherever the build VM ran:

```bash
gcloud compute images list --no-standard-images --filter="family=ub-carla-server"
gcloud compute instances stop carla-build --zone=ZONE
gcloud compute images create ub-carla-server-vN \
  --source-disk=carla-build --source-disk-zone=ZONE \
  --family=ub-carla-server --storage-location=us
gcloud compute images describe ub-carla-server-vN --format="value(status)"   # READY
```

The deploy script always uses the newest image in the family.

## 6. Clean up

After the image is `READY`, delete the build VM. Delete the region's NAT router
too, unless a server VM in that region still uses it:

```bash
gcloud compute instances delete carla-build --zone=ZONE
gcloud compute routers delete nat-router --region=REGION
```

Images cost about $0.05 per GB per month. Delete old versions you no longer need
with `gcloud compute images delete ub-carla-server-vOLD`.

## Sharing the image

To let someone deploy from this image into their own project, grant them
`roles/compute.imageUser` on the project that holds the image. They then deploy
with `--image-project YOUR_PROJECT`.
