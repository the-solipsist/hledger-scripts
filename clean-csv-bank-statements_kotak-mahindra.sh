#!/bin/bash
sed -i.bak '/Sl/,$!d' $1	# remove lines before "Sl"
sed -i '/^Opening/,$d' $1	# remove lines after "Opening balance"
sed -i 's/"="//g' $1		# remove all "="
sed -i 's/\"\"\"/\"/g' $1	# remove all additional quotes
