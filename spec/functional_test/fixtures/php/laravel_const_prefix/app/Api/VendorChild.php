<?php

namespace App\Api;

use Vendor\Package\Thing;

// The parent is not in the app: a constant it might declare is not read.
class VendorChild extends Thing implements HasV
{
}
