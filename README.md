# Fazenda Cogumelo

Joins the parts of each episode of the series into one video, on GitHub Actions.

- `join.sh` downloads the parts of an episode and joins them with ffmpeg (a straight cut, same size and frame rate as part 1).
- `.github/workflows/join-episodes.yml` runs it by hand ("Run workflow") and keeps the joined videos for 3 days as the run's artifact `episodes`.
- The list of clips is the repository secret `CLIPS`: one block per episode, blocks separated by an empty line, first line the episode's file name, then one address per part.

```
gh workflow run join-episodes.yml
gh workflow run join-episodes.yml -f only="ep08-confissao-no-corredor"
gh run download <run id> -n episodes -D <folder>
```
