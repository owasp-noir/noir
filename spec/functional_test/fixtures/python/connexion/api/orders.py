from flask import jsonify


class Orders:
    @staticmethod
    def create(order):
        return jsonify({"sku": order["sku"], "coupon": order.get("coupon")})
