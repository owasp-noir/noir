<?php
// The public half of `demo_split`, registered from another file.
add_action( 'wp_ajax_nopriv_demo_split', 'demo_split' );
$example_hook = "add_action('wp_ajax_nopriv_demo_save', 'demo_save')";
