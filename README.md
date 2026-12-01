# StravaPremiumFix — arm64e build

This repository builds `StravaPremiumFix.dylib` for **arm64 + arm64e** using
Theos on a GitHub Actions macOS runner.  The local Linux build could only emit
arm64, which crashed in the arm64e arm64e process (PAC / Swift Data issue in
the Apollo URLSession delegate hook).  A native arm64e build should fix that.

## How to build

1. Create a new **empty** GitHub repository.
2. Push the contents of this folder to the repository root:

   ```sh
   cd gha
   git init
   git add .
   git commit -m "StravaPremiumFix arm64e build"
   git branch -M main
   git remote add origin https://github.com/<USER>/<REPO>.git
   git push -u origin main
   ```

3. Open **Actions → Build StravaPremiumFix → Run workflow**.
4. When it finishes, download the artifact `StravaPremiumFix-arm64e`.
5. Inside it: `libStravaPremiumFix.dylib`. Rename it to
   `StravaPremiumFix.dylib` and add it to the Strava project **instead of the
   old premium fix**.

## Security note

Do **not** use a token pasted in chat.  If you want the assistant to push for
you, create a new fine-grained token with `Contents: Read and write` and
`Workflows: Read and write`, save it to a local file on the server (not chat),
and give the repository URL.  Never commit the token to the repository.
