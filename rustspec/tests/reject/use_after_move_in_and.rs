struct D {
    id: i32,
}

impl Drop for D {
    fn drop(&mut self) {
        println!("{}", self.id);
    }
}

fn eat(d: D) -> bool { true }

fn main() {
    let c = true;
    let x = D { id: 1 };
    let r = c && eat(x);
    println!("{}", x.id);
}
