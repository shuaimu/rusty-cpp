enum E {
    A,
}

impl Drop for E {
    fn drop(&mut self) {
        println!("{}", 1);
    }
}

fn main() {
    let e = E::A;
}
