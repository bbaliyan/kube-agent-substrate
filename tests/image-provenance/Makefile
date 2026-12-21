# Image provenance. CI calls these targets. See docs/image-provenance.md.
#   METADATA  --metadata-file of the publish build
#   IMAGE     image name without tag, such as ghcr.io/owner/name
#   COMMIT    commit that the image must come from
#   SOURCE    repository URL that the image must come from

.PHONY: test verify

test:
	bash test.sh

# Prints the immutable reference, and only when the published image passes.
verify:
	@bash verify.sh "$(METADATA)" "$(IMAGE)" "$(COMMIT)" "$(SOURCE)"
