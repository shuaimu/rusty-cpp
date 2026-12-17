struct E {}

impl Drop for E {
    fn drop(&mut self) {
        println!("{}", 1);
    }
}

fn main() {
    let e = E {};
    let f = e;
    println!("{}", 2);
}
