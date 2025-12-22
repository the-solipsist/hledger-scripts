#!/usr/bin/env bash
sed -i.bak '/^Txn/,$!d' $1	# delete lines before the line starting with 'Txn'
sed -i "s/'//g" $1		# remove all single quotes
sed -i 's/^[ \t]*//' $1		# remove all tabs
sed -i '/^$/d' $1		# 
sed -i '/^Specified/ d' $1	# remove lines starting with "Specified"
sed -i '/^Account/ d' $1	# remove lines starting with "Account"
sed -i '/^Opening/ d' $1	# remove lines starting with "Closing"
sed -i '/^Closing/ d' $1	# remove lines 
sed -i '1n;/^Txn/d' $1
awk -i inplace '!a[$0]++' $1
